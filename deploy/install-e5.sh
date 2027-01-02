#!/bin/sh
# SIMGate 设备端安装/升级脚本 — 畅行60（ZTE 7552N，E5 固件，OpenWrt 25.x aarch64）
#
# 在设备上以 root 运行，前提是新二进制已上传到设备（默认 /tmp/simgated.new），
# 如需同时更新启动脚本，把 deploy/simgated-e5.init 上传为 /tmp/simgated.init。
#
#   sh /tmp/install-e5.sh [/tmp/simgated.new] [选项]
#
# 选项：
#   --no-audio-config   不改 /etc/config/e5-audio（保留设备原值；默认写 volume=5、call_volume=15）
#   --no-ring-quiet     不关设备本体铃声（默认关，来电/短信只让 iPhone 响）
#   --no-sysupgrade     不改 /etc/sysupgrade.conf 的保留清单
#   --backup            安装成功后刷新 /etc/e5/simgate-backup.tar.gz
#   --rollback          不回滚安装，改用 /root/simgated.prev-<md5> 中最近一份恢复并重启
#
# 脚本只动这些位置：/usr/bin/simgated、/etc/init.d/simgated、/etc/rc.d/*simgated、
# /etc/config/e5-audio、/etc/config/e5-plugin-phone、/etc/config/e5-notify、
# /etc/sysupgrade.conf、/root/simgated.prev-<md5>、/etc/e5/simgate-backup.tar.gz（--backup）。
# 配对状态与本地 CA（/etc/simgate）不会被改。
set -u

PROG=/usr/bin/simgated
INIT=/etc/init.d/simgated
NEW=/tmp/simgated.new
DO_AUDIO=1
DO_RING=1
DO_SYSUP=1
DO_BACKUP=0
DO_ROLLBACK=0

die() { echo "install-e5: $*" >&2; exit 1; }
note() { echo "install-e5: $*"; }

for arg in "$@"; do
	case "$arg" in
	--no-audio-config) DO_AUDIO=0 ;;
	--no-ring-quiet) DO_RING=0 ;;
	--no-sysupgrade) DO_SYSUP=0 ;;
	--backup) DO_BACKUP=1 ;;
	--rollback) DO_ROLLBACK=1 ;;
	--*) die "未知选项 $arg" ;;
	*) NEW="$arg" ;;
	esac
done

[ "$(id -u)" = "0" ] || die "需要 root 运行"
[ -d /etc/e5 ] || note "警告：没看到 /etc/e5，这看起来不是 E5 固件（畅行60），继续但请确认设备型号"

stop_daemon() {
	if [ -x "$INIT" ]; then "$INIT" stop 2>/dev/null || true; fi
	i=0
	while pidof simgated >/dev/null 2>&1; do
		i=$((i + 1))
		if [ "$i" -ge 8 ]; then
			note "进程 8 秒未退出，强制结束"
			killall -9 simgated 2>/dev/null || true
			break
		fi
		sleep 1
	done
	# procd 停服务后可能留着一个正在退出的实例，给它一点时间释放 8080
	sleep 1
}

start_and_check() {
	[ -x "$INIT" ] || die "缺 /etc/init.d/simgated"
	"$INIT" enable 2>/dev/null || true
	"$INIT" start || die "启动失败（看 logread -e simgated）"
	i=0
	INFO=""
	while [ "$i" -lt 12 ]; do
		sleep 1
		INFO=$(wget -q -T 2 -O - "http://127.0.0.1:8080/api/v1/info?nc=$$" 2>/dev/null) || INFO=""
		[ -n "$INFO" ] && break
		i=$((i + 1))
	done
	[ -n "$INFO" ] || {
		echo "最近日志：" >&2
		logread -e simgated 2>/dev/null | tail -20 >&2
		die "服务已启动但 8080 无响应"
	}
	note "md5: $(md5sum "$PROG" | cut -d' ' -f1)  pid: $(pidof simgated)"
	note "info: $INFO"
}

if [ "$DO_ROLLBACK" = 1 ]; then
	PREV=$(ls -t /root/simgated.prev-* 2>/dev/null | head -1)
	[ -n "$PREV" ] || die "没有可回滚的备份（/root/simgated.prev-*）"
	note "回滚到 $PREV"
	stop_daemon
	cp -p "$PREV" "$PROG" || die "复制备份失败"
	start_and_check
	note "已回滚（修改 /etc/config 或 /etc/init.d 不会被回滚，如需连配置一起回退请解 /etc/e5/simgate-backup.tar.gz）"
	exit 0
fi

# ---------- 安装 / 升级 ----------
[ -f "$NEW" ] || die "找不到新二进制 $NEW（先从 PC 上传）"
NEWMD5=$(md5sum "$NEW" | cut -d' ' -f1)
note "新二进制 $NEW md5=$NEWMD5"

OLDPREV=""
if [ -f "$PROG" ]; then
	OLDM=$(md5sum "$PROG" | cut -d' ' -f1)
	if [ "$OLDM" = "$NEWMD5" ]; then
		note "二进制相同（md5=$OLDM），仅更新启动脚本/配置并重启"
		OLDPREV=$(ls -t /root/simgated.prev-* 2>/dev/null | head -1 || true)
	else
		OLDPREV="/root/simgated.prev-$OLDM"
		cp -p "$PROG" "$OLDPREV" || die "备份旧二进制失败"
		note "旧二进制已备份到 $OLDPREV"
	fi
fi

if [ -f /tmp/simgated.init ]; then
	stop_daemon
	cp /tmp/simgated.init "$INIT" || die "写 $INIT 失败"
	chmod 755 "$INIT"
	note "启动脚本已更新：$INIT（记得按需改 -name \"Changxing-60\"）"
else
	stop_daemon
fi

cp "$NEW" "$PROG" || die "写 $PROG 失败"
chmod 755 "$PROG"
if ! "$PROG" version; then
	note "新二进制无法执行，恢复旧版"
	[ -n "$OLDPREV" ] && [ -x "$OLDPREV" ] && cp -p "$OLDPREV" "$PROG"
	die "新二进制损坏或架构不符（应为本机 linux/arm64）"
fi

if [ "$DO_AUDIO" = 1 ]; then
	[ -f /etc/config/e5-audio ] || touch /etc/config/e5-audio
	uci set e5-audio.main.enabled='1' || note "警告：e5-audio.main.enabled 设置失败（固件结构不同？）"
	uci set e5-audio.main.volume='5'
	uci set e5-audio.main.call_volume='15'
	uci commit e5-audio
	note "e5-audio: enabled=1 volume=5 call_volume=15（通话最大音量，铃声/媒体档 5）"
fi

if [ "$DO_RING" = 1 ]; then
	[ -f /etc/config/e5-plugin-phone ] || touch /etc/config/e5-plugin-phone
	uci set e5-plugin-phone.settings.ring_sound='0' || note "警告：e5-plugin-phone 设置失败"
	uci set e5-plugin-phone.settings.ring_tone='call'
	uci commit e5-plugin-phone
	[ -f /etc/config/e5-notify ] || touch /etc/config/e5-notify
	uci set e5-notify.sms.sound='0' || note "警告：e5-notify 设置失败"
	uci set e5-notify.sms.vibrate='1'
	uci commit e5-notify
	note "设备本体铃声/短信提示音已关（来电短信只让 iPhone 响）"
fi

if [ "$DO_SYSUP" = 1 ]; then
	touch /etc/sysupgrade.conf
	for p in /etc/simgate/ /etc/init.d/simgated /etc/rc.d/S95simgated /etc/rc.d/K10simgated /usr/bin/simgated; do
		grep -qxF "$p" /etc/sysupgrade.conf || echo "$p" >>/etc/sysupgrade.conf
	done
	note "/etc/sysupgrade.conf 保留清单已补全（注意：畅行60 安装器升级不读它，升级后仍要按 runbook 恢复）"
fi

start_and_check

if [ "$DO_BACKUP" = 1 ]; then
	[ -d /etc/e5 ] || die "没有 /etc/e5，无法备份"
	tar -czf /etc/e5/simgate-backup.tar.gz --exclude=etc/simgate/update -C / \
		etc/config etc/simgate etc/sysupgrade.conf \
		etc/init.d/simgated etc/rc.d/S95simgated etc/rc.d/K10simgated usr/bin/simgated \
		|| die "刷新 /etc/e5/simgate-backup.tar.gz 失败"
	note "已刷新 /etc/e5/simgate-backup.tar.gz（$(ls -l /etc/e5/simgate-backup.tar.gz | awk '{print $5}') 字节，含当前二进制与 /etc/config、/etc/simgate）"
fi

note "完成。回滚：sh $0 --rollback"
