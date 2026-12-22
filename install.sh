#!/bin/sh
# Установщик luci-app-trusttunnel для OpenWrt 25.12+.
#   sh -c "$(wget -O - https://raw.githubusercontent.com/NooBiToo/TrustTunnelOpenWrt/main/install.sh)"
set -e

REPO="${TT_REPO:-NooBiToo/TrustTunnelOpenWrt}"
CLIENT_DIR=/opt/trusttunnel_client
CLIENT_RAW=https://raw.githubusercontent.com/TrustTunnel/TrustTunnelClient
CLIENT_RELEASE=https://api.github.com/repos/TrustTunnel/TrustTunnelClient/releases/latest
# Версия клиента на случай, когда GitHub API не ответил. Раньше в этом случае
# ставилась версия, зашитая в установщик вендора, но с 1.3.0 так нельзя: там
# по-прежнему 1.1.5, а сам установщик отказывается ставить архив с отдельным
# setup_wizard, который в 1.1.5 есть. Поднимать вместе с проверенным релизом.
CLIENT_FALLBACK_VERSION=1.3.0

say()  { printf '%s\n' "$*"; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

# --- Проверки окружения -------------------------------------------------------
[ -f /etc/openwrt_release ] || die "this script is for OpenWrt only"
# Файл существует только на роутере, линтеру его не видно.
# shellcheck disable=SC1091
. /etc/openwrt_release

major=$(printf '%s' "$DISTRIB_RELEASE" | cut -d. -f1)
case "$major" in
	[0-9]*) [ "$major" -ge 25 ] || die "OpenWrt 25.12 or newer is required (found $DISTRIB_RELEASE)" ;;
	*)      say "warning: cannot parse release '$DISTRIB_RELEASE', continuing" ;;
esac

command -v apk >/dev/null 2>&1 || die "apk not found; this package targets OpenWrt 25.12+"

# Архитектура проверяется здесь, ДО установки чего бы то ни было: раньше эта
# проверка стояла после установки пакета luci-app-trusttunnel и клиента, и
# неподдерживаемая платформа обнаруживалась уже после того как в системе
# появлялась запись в меню LuCI и служба без работающего бинарника клиента —
# то есть отказ оставлял после себя мёртвый огрызок установки вместо чистого
# выхода.
say "== Checking architecture"
# Проверяется `uname -m`, а НЕ `apk --print-arch`. Это принципиально: сам пакет
# архитектурно-независим (PKGARCH:=all, внутри только скрипты), а ограничение
# идёт от бинарника клиента, который ставит установщик вендора — и он выбирает
# сборку именно по `uname -m`. Это разные пространства имён, и расхождение не
# теоретическое: пакетные цели OpenWrt `arm_*` включают устройства на ARMv5 и
# ARMv6 (arm_arm926ej-s, arm_xscale, arm_arm1176jzf-s_vfp), где `uname -m`
# отдаёт armv5tel или armv6l, а вендор принимает только armv7l и armv8l.
# Прежняя проверка по `arm_*` такие роутеры ПРОПУСКАЛА, пакет ставился, и
# отказ приходил уже от вендора — то есть после установки, оставляя пункт в
# меню и службу без клиента.
#
# Список сверен с scripts/install.sh вендора: принимаются x86_64, armv7,
# aarch64, mips, mipsel. Порядок байт для mips вендор определяет сам, поэтому
# здесь достаточно пропустить оба варианта.
arch=$(uname -m 2>/dev/null)
case "$arch" in
	x86_64|x86-64|x64|amd64) say "   CPU: x86_64" ;;
	aarch64|arm64)           say "   CPU: aarch64" ;;
	armv7l|armv8l)           say "   CPU: armv7" ;;
	mips|mipsel)             say "   CPU: $arch (endianness is resolved by the vendor installer)" ;;
	*) die "unsupported CPU '$arch'; the TrustTunnel client ships only for x86_64, aarch64, armv7, mips and mipsel — this covers most modern routers, but not ARMv5/ARMv6, mips64, riscv64 or powerpc devices" ;;
esac

say "== Installing dependencies"
apk update
apk add kmod-tun ip-full curl ca-bundle

# --- dnsmasq с поддержкой nftset ----------------------------------------------
# Проверено на живом OpenWrt 25.12.5: штатный dnsmasq всегда собран с
# no-nftset, поэтому этот вопрос увидит практически каждый. Без dnsmasq-full
# режим «обход по списку» — а он выбран по умолчанию — не работает вовсе, так
# что вариант по умолчанию здесь «да». Но замена системного пакета
# перезапускает DNS на роутере, поэтому без подтверждения этого не делаем.
if dnsmasq --version 2>/dev/null | grep -q 'no-nftset'; then
	say ""
	say "The bundled dnsmasq is built without nftset support, which the"
	say "default \"bypass by list\" mode requires — that mode cannot work"
	say "without it. Installing dnsmasq-full replaces the bundled package"
	say "and restarts DNS on this router."
	printf 'Install dnsmasq-full now? [Y/n] '
	# Без "|| answer=y" отсутствие терминала (запуск из скрипта, из cron,
	# конвейером через `sh -c "$(wget -O - ...)"` без stdin) даёт `read`
	# нулевую строку, и под `set -e` ненулевой код возврата read обрывает
	# установщик молча — уже ПОСЛЕ того как зависимости установлены. Ответ
	# по умолчанию тот же, что и без ввода вообще ("да"): dnsmasq-full — то,
	# что нужно для default-режима.
	read -r answer || answer=y
	case "$answer" in
		n|N) say "Skipped. Only \"everything through VPN\" mode will work." ;;
		*)   apk add dnsmasq-full ;;
	esac
fi

# --- https-dns-proxy ----------------------------------------------------------
# Нужен только режиму «шифрованный DNS (DoH)» для доменов из списков и захвату
# общего DNS сети. По умолчанию выбран обычный DNS, так что вопрос не «нужно ли»,
# а «хотите ли»: установка https-dns-proxy меняет DNS всей сети — его init
# прописывает dnsmasq noresolv и свои локальные server=. Поэтому ответ по
# умолчанию «нет», он же при отсутствии терминала. Если пакет уже стоит, не
# спрашиваем.
if [ ! -x /usr/sbin/https-dns-proxy ]; then
	say ""
	say "https-dns-proxy is optional. It provides encrypted DNS (DNS-over-HTTPS)"
	say "for the domains on your lists and can take over DNS for the whole"
	say "network, which helps against DNS spoofing by some providers. Installing"
	say "it reconfigures dnsmasq on this router."
	printf 'Install https-dns-proxy now? [y/N] '
	read -r answer || answer=n
	case "$answer" in
		y|Y) apk add https-dns-proxy || say "warning: https-dns-proxy failed to install; plain DNS stays available" ;;
		*)   say "Skipped. You can install it later with: apk add https-dns-proxy" ;;
	esac
fi

# --- Пакет --------------------------------------------------------------------
say "== Fetching the latest package release"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM

curl -fsSL "https://api.github.com/repos/$REPO/releases/latest" > "$tmp/release.json" \
	|| die "cannot reach the GitHub API for $REPO"

# Аргумент подставляется в выражение sed БЕЗ экранирования регекс-метасимволов,
# поэтому безопасен только для тех буквальных строк, которыми эта функция
# вызывается ниже ('luci-app-trusttunnel', 'luci-i18n-trusttunnel') — не для
# произвольного ввода.
pick_asset() {
	sed -n 's/.*"browser_download_url": *"\([^"]*'"$1"'[^"]*\.apk\)".*/\1/p' \
		"$tmp/release.json" | head -n1
}

url=$(pick_asset 'luci-app-trusttunnel')
[ -n "$url" ] || die "cannot find a luci-app-trusttunnel .apk in the latest release of $REPO"

# luci.mk собирает из po/ru ОТДЕЛЬНЫЙ пакет luci-i18n-trusttunnel-ru. Без него
# интерфейс остаётся англоязычным, хотя перевод в репозитории есть, поэтому его
# тоже надо забрать. Имя выводится из LUCI_BASENAME, то есть из имени каталога
# пакета.
i18n_url=$(pick_asset 'luci-i18n-trusttunnel')

say "   $url"
curl -fsSL -o "$tmp/pkg.apk" "$url" || die "failed to download $url"
if [ -n "$i18n_url" ]; then
	say "   $i18n_url"
	# Отказ НЕ фатален, как и отказ установки этого пакета ниже: релиз без
	# перевода — ухудшенный, а не сломанный, и прерывать из-за него уже
	# скачанный основной пакет неправильно.
	curl -fsSL -o "$tmp/i18n.apk" "$i18n_url" \
		|| { rm -f "$tmp/i18n.apk"; say "warning: could not download the translation package; the interface will be English"; }
else
	say "   note: no translation package in this release; the interface will be English"
fi

# --- Установщик клиента -------------------------------------------------------
# Версия выбирается и установщик вендора скачивается ЗДЕСЬ, до остановки
# службы: опечатка в TT_CLIENT_VERSION или недоступный GitHub должны обрывать
# скрипт, пока туннель ещё работает, а не после того как его сняли.
#
# Версия передаётся явно (-V) из последнего релиза вендора. Без неё установщик
# ставит зашитую в него версию, а вендор перестал её поднимать: и в master, и
# в теге v1.3.0 там по-прежнему 1.1.5. Выходило, что страница состояния
# предлагает 1.1.7, а повторный install.sh снова ставит 1.1.5 — тот, что
# падает на роутерах без IPv6 (TrustTunnelClient#92). TT_CLIENT_VERSION
# закрепляет версию вручную, например для отката. Если GitHub API не ответил,
# ставится CLIENT_FALLBACK_VERSION: старый клиент лучше, чем никакого.
#
# Сам установщик берётся из тега ТОЙ ЖЕ версии, а не из master, — так велит и
# вендор. Установщик 1.3.0 отказывается ставить архив, в котором есть
# отдельный setup_wizard ("Use the installer from the matching release"), а он
# есть во всех 1.1.x. Из master откат на 1.1.x через TT_CLIENT_VERSION
# обрывался бы этой ошибкой посреди установки, когда прежний клиент уже удалён.
# Флаги -a, -o и -V у установщиков 1.1.5, 1.1.12 и 1.3.0 одинаковые.
say "== Fetching the TrustTunnel client installer"
client_ver=${TT_CLIENT_VERSION:-}
if [ -z "$client_ver" ]; then
	client_ver=$(curl -fsSL "$CLIENT_RELEASE" 2>/dev/null \
		| sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -n1)
	if [ -z "$client_ver" ]; then
		client_ver=$CLIENT_FALLBACK_VERSION
		say "warning: cannot find the latest client release; installing $client_ver"
	fi
fi
client_ver=${client_ver#v}
say "   version $client_ver"
# Скрипт скачивается в файл, а не идёт конвейером в sh: у `curl | sh`
# недоступный адрес (опечатка в TT_CLIENT_VERSION даёт 404) превращался в
# пустой скрипт, который «успешно» ничего не делал.
curl -fsSL -o "$tmp/client-install.sh" "$CLIENT_RAW/refs/tags/v$client_ver/scripts/install.sh" \
	|| die "cannot download the installer of TrustTunnel client $client_ver; is there such a release?"

# Служба останавливается перед подменой файлов: иначе работающий клиент
# продолжит крутить старую конфигурацию.
# Запомнить, работала ли служба: в конце её надо вернуть в прежнее состояние.
# Просто запускать в конце нельзя — на ПЕРВОЙ установке служба стартовать не
# должна, endpoint ещё не настроен. Просто не запускать тоже нельзя: тогда
# пользователь с работающим туннелем обновляется и остаётся без туннеля до
# ручного вмешательства, потому что `apk add` наш сервис не поднимает.
was_running=0
if [ -x /etc/init.d/trusttunnel ]; then
	/etc/init.d/trusttunnel running >/dev/null 2>&1 && was_running=1
	say "== Stopping the running service"
	/etc/init.d/trusttunnel stop || true
fi

say "== Installing the package"
apk add --allow-untrusted "$tmp/pkg.apk"
if [ -f "$tmp/i18n.apk" ]; then
	apk add --allow-untrusted "$tmp/i18n.apk" \
		|| say "warning: the translation package failed to install; the interface will be English"
fi

# --- Бинарь клиента -----------------------------------------------------------
# $arch уже проверен и напечатан выше, до установки чего бы то ни было.
say "== Installing the TrustTunnel client binary"
mkdir -p "$CLIENT_DIR"
# Флаг -a y обязателен. Скрипт вендора задаёт вопросы чтением из /dev/tty, и
# один из них — «убедитесь, что клиент остановлен, продолжать?» — возникает
# при ПОВТОРНОЙ установке, то есть на обычном пути обновления. Без флага
# установщик там повиснет, а в неинтерактивном окружении (запуск из скрипта
# или из cron) чтение из /dev/tty ещё и недоступно вовсе. Ответ «да» здесь
# правдив: службу мы остановили выше, до подмены бинарника. Версию и сам
# установщик выбрали выше, до остановки службы.
sh "$tmp/client-install.sh" -a y -o "$CLIENT_DIR" -V "$client_ver" \
	|| die "the TrustTunnel client installer failed"
[ -x "$CLIENT_DIR/trusttunnel_client" ] || die "client binary was not installed"

say "== Restarting LuCI backend"
/etc/init.d/rpcd restart >/dev/null 2>&1 || true

# Вернуть службу в прежнее состояние. Запускаем только если она РАБОТАЛА до
# установки: `apk add` наш сервис не поднимает, поэтому без этого пользователь
# с работающим туннелем обновляется и остаётся без туннеля. Безусловный запуск
# тоже неверен — на первой установке endpoint ещё не настроен.
if [ "$was_running" = "1" ]; then
	say "== Starting the service back up"
	/etc/init.d/trusttunnel start \
		|| say "warning: the service did not start; see 'logread -e trusttunnel'"
fi

# --- Списки -------------------------------------------------------------------
# Без скачанных списков обход пуст: домены и подсети (например Telegram, чьи
# клиенты ходят на IP напрямую) в правила не попадают, а первое обновление
# наступило бы только ночью по cron. Поэтому первый раз качаем сразу.
# update_lists при включённой службе применяет правила к ядру, а у остановленной
# службы с enabled=1 это подняло бы blackhole-маршрут без клиента. Такой случай
# пропускаем: службу поднимет пользователь, а списки подтянет cron.
if [ "$was_running" = "1" ] || [ "$(uci -q get trusttunnel.main.enabled)" != "1" ]; then
	say "== Downloading the selected lists"
	/etc/init.d/trusttunnel update_lists \
		|| say "warning: could not download the lists; use \"Update now\" in LuCI later"
fi

say ""
say "== Done"
say ""
say "Open LuCI: Services -> TrustTunnel -> Settings"
say "Fill in the endpoint (or import the config your server generated),"
say "pick the lists you need, then enable the service."
