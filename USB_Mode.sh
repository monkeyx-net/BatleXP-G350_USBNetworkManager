#!/bin/bash
# USB_Mode.sh - switch the USB-C port between NETWORK and CHARGE.
#
#   (no args)  toggle: network -> charge, charge -> network
#   net        USB network on (console 192.168.7.2 / 192.168.137.2)
#   charge     USB network off; the port only charges
#   adb        ADB over USB instead of a network (also used by "net" when
#              the kernel has no USB network gadget, e.g. Knulli on RGB30)
#   status     print the current state
#
# If the firmware's kernel has a host-only USB port (muOS/AmberELEC on the
# G350), "net" instead uses a USB Ethernet adapter, phone USB tethering or a
# Prolific host-to-host link cable plugged into the port (DHCP, else static).
#
# Works on ArkOS/dArkOS, ROCKNIX/JELOS, Knulli/Batocera, AmberELEC and muOS,
# on RK3326 (dwc2, e.g. G350) and RK3566 (dwc3, e.g. RGB30) consoles.
# Needs USB device mode enabled; run USB_Gadget_Setup.sh once if it says so.
# If the firmware has its own gadget (MTP/ADB) on the port, it is paused while
# the network is on and restored in charge mode.

export PATH="/usr/sbin:/sbin:/usr/bin:/bin:$PATH"
SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo"

# Launched from EmulationStation on a console TTY (ArkOS-style): show output.
if [ -z "$SSH_CONNECTION" ] && [ ! -t 1 ] && [ -e /dev/tty1 ]; then
    $SUDO chmod 666 /dev/tty1 2>/dev/null
    [ -w /dev/tty1 ] && exec >/dev/tty1 2>&1
fi

G=/sys/kernel/config/usb_gadget/usbnet
STATE=/tmp/usbnet
NETS="192.168.137 10.42.0 192.168.7"   # Windows ICS, Linux NM shared, direct

say() { echo "[usbnet] $*"; }

FUNCS="rndis ncm ecm"                  # configfs functions, in order of preference

iface() {
    local f
    [ -s "$STATE.host" ] && { cat "$STATE.host"; return; }   # host-side adapter mode
    for f in $FUNCS; do
        [ -f "$G/functions/$f.usb0/ifname" ] && { cat "$G/functions/$f.usb0/ifname"; return; }
    done
    # Legacy g_ether. On host-only kernels a usb0 belongs to a tethered phone.
    [ -d /sys/class/net/usb0 ] && ! host_only && echo usb0
}

is_up() { local i; i=$(iface); [ -n "$i" ] && ip -4 addr show dev "$i" 2>/dev/null | grep -q 'inet '; }

serial() {
    local s
    s=$(tr -d '\0' < /proc/device-tree/serial-number 2>/dev/null)
    [ -z "$s" ] && s=$(awk '/^Serial/{print $3}' /proc/cpuinfo 2>/dev/null)
    [ -z "$s" ] && s=$(head -c 16 /etc/machine-id 2>/dev/null)
    printf '%s' "${s:-0000000000000000}"
}

# Pause any firmware gadget (MTP/ADB...) that holds $1, and force the
# USB-C role switch to device mode. Both are undone by fw_restore.
fw_release() {
    local udc=$1 u name cur r
    for u in /sys/kernel/config/usb_gadget/*/UDC; do
        [ -f "$u" ] || continue
        name=$(basename "$(dirname "$u")")
        [ "$name" = usbnet ] && continue
        cur=$($SUDO cat "$u" 2>/dev/null)
        [ -n "$cur" ] && [ "$cur" = "$udc" ] || continue
        say "Releasing $udc from firmware gadget '$name'"
        echo "$name $cur" >> "$STATE.prev"
        echo '' | $SUDO tee "$u" >/dev/null 2>&1
    done
    for r in /sys/class/usb_role/*/role; do
        [ -f "$r" ] || continue
        cur=$(cat "$r" 2>/dev/null)
        [ -z "$cur" ] || [ "$cur" = device ] && continue
        echo "$r $cur" >> "$STATE.role"
        echo device | $SUDO tee "$r" >/dev/null 2>&1
    done
}

fw_restore() {
    local name udc r role ok
    if [ -f "$STATE.prev" ]; then
        while read -r name udc; do
            [ -n "$name" ] && [ -f "/sys/kernel/config/usb_gadget/$name/UDC" ] || continue
            ok=""
            for _ in 1 2 3 4 5 6 7 8 9 10; do   # adbd/FunctionFS may need a moment
                echo "$udc" | $SUDO tee "/sys/kernel/config/usb_gadget/$name/UDC" >/dev/null 2>&1 && { ok=1; break; }
                sleep 0.5
            done
            if [ -n "$ok" ]; then
                say "Gave $udc back to firmware gadget '$name'"
            else
                say "Could not give $udc back to '$name'; toggle MTP/ADB in the firmware or reboot."
            fi
        done < "$STATE.prev"
        rm -f "$STATE.prev"
    fi
    if [ -f "$STATE.role" ]; then
        while read -r r role; do
            [ -f "$r" ] && echo "$role" | $SUDO tee "$r" >/dev/null 2>&1
        done < "$STATE.role"
        rm -f "$STATE.role"
    fi
}

# cfs STEP 'commands': run commands inside $G as root. On failure set
# $step and $err (the kernel's message, without the shell's prefix).
cfs() {
    step=$1
    err=$($SUDO sh -e -c "cd '$G' && { $2; }" 2>&1) && return 0
    err=$(printf '%s\n' "$err" | grep -v '^$' | tail -n1 | sed 's/.*: //')
    [ -n "$err" ] || err="failed"
    return 1
}

# kcfg PATTERN: false only when the kernel config proves no option matching
# PATTERN (e.g. 'USB_ETH') is built (=y or =m). No readable config: true.
# (Don't test [ -r /proc/config.gz ]: it can be false even for root.)
kcfg() {
    if [ -z "$KCFG_READ" ]; then
        KCFG_READ=1
        KCFG=$( { zcat /proc/config.gz || gzip -dc < /proc/config.gz; } 2>/dev/null)
        [ -n "$KCFG" ] || KCFG=$(cat "/boot/config-$(uname -r)" 2>/dev/null)
    fi
    printf '%s\n' "$KCFG" | grep -q '^CONFIG_USB_' || return 0   # no usable config: just try
    printf '%s\n' "$KCFG" | grep -qE "^CONFIG_($1)=[ym]"
}
net_funcs_built() { kcfg 'USB_CONFIGFS_(RNDIS|NCM|ECM|ECM_SUBSET|EEM)'; }
g_ether_built()   { kcfg 'USB_ETH'; }

has_udc() { [ -n "$(ls /sys/class/udc 2>/dev/null)" ]; }

# True when the running device tree already puts a USB port in device mode.
dt_peripheral() {
    local f
    for f in $(find /proc/device-tree/ -name dr_mode 2>/dev/null); do
        [ "$(tr -d '\0' < "$f")" = peripheral ] && return 0
    done
    return 1
}

# udc_ready: true when there is a USB device controller. If the controller
# driver is a module that isn't loaded yet, load it first.
udc_ready() {
    has_udc && return 0
    $SUDO modprobe dwc2 2>/dev/null; $SUDO modprobe dwc3 2>/dev/null
    for _ in 1 2 3 4 5; do has_udc && return 0; sleep 0.3; done
    no_udc_hint
    return 1
}

# True when the kernel's USB driver is built host-only (e.g. muOS/AmberELEC
# on RK3326): the port can never be a USB device, whatever the DTB says.
host_only() { ! has_udc && $SUDO dmesg 2>/dev/null | grep -q 'dr_mode forced to host'; }

no_udc_hint() {
    if host_only; then
        say "No USB device controller: this firmware's kernel has its USB driver built"
        say "host-only (dmesg: 'dr_mode forced to host'). The console can't act as a USB"
        say "network/ADB device, but 'net' can use a USB Ethernet adapter, phone USB"
        say "tethering or a USB link cable instead."
    elif dt_peripheral; then
        say "No USB device controller, though the device tree already sets the port to"
        say "device mode. This firmware's kernel has no USB gadget (device) driver."
    else
        say "No USB device controller: the port is in host mode."
        say "Run USB_Gadget_Setup.sh once, then reboot (reboot even if it says"
        say "'already in device mode')."
    fi
}

gadget_up() {
    [ -n "$(iface)" ] && return 0
    udc_ready || return 1

    local s hex mac_dev mac_host udc f FUNC="" step="" err=""
    s=$(serial)
    hex=$(printf '%s' "$s" | tr -cd '0-9a-fA-F' | tr 'A-F' 'a-f' | head -c 6)
    hex=$(printf '%-6s' "$hex" | tr ' ' '0')
    mac_dev="02:${hex:0:2}:${hex:2:2}:${hex:4:2}:00:01"
    mac_host="02:${hex:0:2}:${hex:2:2}:${hex:4:2}:00:02"
    udc=$(ls /sys/class/udc | head -n1)

    # net_on has already checked that the kernel can do USB networking, so
    # it's safe to take the port from the firmware's gadget (MTP/ADB).
    fw_release "$udc"

    # 1) Legacy g_ether (proven on ArkOS/dArkOS, handles Windows+mac+Linux)
    if $SUDO modprobe g_ether iSerialNumber="$s" dev_addr="$mac_dev" host_addr="$mac_host" 2>/dev/null \
        || $SUDO modprobe g_ether 2>/dev/null; then
        for _ in 1 2 3 4 5 6 7 8 9 10; do [ -n "$(iface)" ] && return 0; sleep 0.3; done
        $SUDO modprobe -r g_ether 2>/dev/null   # loaded but never bound: free the UDC
    fi

    # 2) configfs gadget: RNDIS, else NCM, else ECM (kernels without g_ether)
    $SUDO modprobe libcomposite 2>/dev/null
    grep -q ' /sys/kernel/config ' /proc/mounts || $SUDO mount -t configfs none /sys/kernel/config 2>/dev/null
    if [ ! -d /sys/kernel/config/usb_gadget ]; then
        say "No USB gadget support in this kernel."
        fw_restore; return 1
    fi
    if ! net_funcs_built; then
        say "g_ether did not create a network interface, and this kernel has no"
        say "configfs RNDIS/NCM/ECM to fall back on."
        fw_restore; return 1
    fi
    if ! err=$($SUDO mkdir -p "$G" 2>&1); then
        step=gadget; err=$(printf '%s\n' "$err" | tail -n1 | sed 's/.*: //')
        say "Could not create the configfs gadget: ${err:-failed} (step: $step)"
        fw_restore; return 1
    fi

    if cfs gadget "
            echo 0x1d6b > idVendor; echo 0x0104 > idProduct
            echo 0x0100 > bcdDevice; echo 0x0200 > bcdUSB
            echo 0xEF > bDeviceClass; echo 0x02 > bDeviceSubClass; echo 0x01 > bDeviceProtocol
            mkdir -p strings/0x409 configs/c.1/strings/0x409
            echo '$s' > strings/0x409/serialnumber
            echo 'Handheld' > strings/0x409/manufacturer
            echo 'USB Network' > strings/0x409/product
            echo 250 > configs/c.1/MaxPower"; then
        step=function; err="kernel has no RNDIS, NCM or ECM gadget function"
        for f in $FUNCS; do
            if [ -d "$G/functions/$f.usb0" ] || $SUDO mkdir "$G/functions/$f.usb0" 2>/dev/null; then
                FUNC=$f; break
            fi
        done
    fi

    if [ -n "$FUNC" ] \
        && cfs function "
            echo $FUNC | tr a-z A-Z > configs/c.1/strings/0x409/configuration
            echo $mac_dev > functions/$FUNC.usb0/dev_addr
            echo $mac_host > functions/$FUNC.usb0/host_addr"; then
        if [ "$FUNC" = rndis ]; then
            # Lets Windows load its RNDIS driver without an .inf. Optional:
            # some kernels expose os_desc but reject parts of it.
            cfs os_desc "
                [ -d os_desc ] || exit 0
                echo 1 > os_desc/use || true
                echo 0xcd > os_desc/b_vendor_code || true
                echo MSFT100 > os_desc/qw_sign || true
                echo RNDIS > functions/rndis.usb0/os_desc/interface.rndis/compatible_id || true
                echo 5162001 > functions/rndis.usb0/os_desc/interface.rndis/sub_compatible_id || true
                [ -e os_desc/c.1 ] || ln -s configs/c.1 os_desc/ || true" || true
        fi
        if cfs config "[ -e configs/c.1/$FUNC.usb0 ] || ln -s functions/$FUNC.usb0 configs/c.1/" \
            && cfs bind "echo $udc > UDC"; then
            case $FUNC in
                ncm) say "Kernel has no RNDIS; using NCM (Windows 10/11, macOS, Linux)." ;;
                ecm) say "Kernel has no RNDIS or NCM; using ECM (macOS, Linux; not Windows)." ;;
            esac
            for _ in 1 2 3 4 5 6 7 8 9 10; do [ -n "$(iface)" ] && return 0; sleep 0.3; done
            say "Gadget bound to $udc but no network interface appeared."
            gadget_down; fw_restore; return 1
        fi
    fi

    [ "$step" = function ] && [ -z "$FUNC" ] && NO_NETFUNC=1
    say "Could not bind $udc: $err (step: $step)"
    case "$step:$err" in
        bind:*busy*) say "Another USB gadget still owns the port. Turn off the firmware's USB/MTP mode." ;;
    esac
    gadget_down; fw_restore
    return 1
}

gadget_down() {
    if [ -d "$G" ]; then
        $SUDO sh -c "
            cd $G
            echo '' > UDC
            rm -f configs/c.1/rndis.usb0 configs/c.1/ncm.usb0 configs/c.1/ecm.usb0 os_desc/c.1
            rmdir configs/c.1/strings/0x409 configs/c.1 strings/0x409
            rmdir functions/rndis.usb0 functions/ncm.usb0 functions/ecm.usb0
            cd .. && rmdir usbnet
        " 2>/dev/null
    fi
    $SUDO modprobe -r g_ether 2>/dev/null
}

# --- ADB fallback for kernels with no USB network gadget (e.g. Knulli on RK3566)
AG=/sys/kernel/config/usb_gadget/usbadb
FFS=/dev/usb-ffs/adb

no_usbnet() { ! g_ether_built && ! net_funcs_built; }
adb_active() { [ -f "$STATE.adb" ]; }

adb_hint() {
    say "On the PC: adb shell"
    say "  or: adb forward tcp:2222 tcp:22 && ssh -p 2222 root@localhost"
}

adb_teardown() {
    $SUDO sh -c "[ -d $AG ] && echo '' > $AG/UDC" 2>/dev/null
    $SUDO killall adbd 2>/dev/null
    for _ in 1 2 3 4 5; do pidof adbd >/dev/null 2>&1 || break; sleep 0.2; done
    $SUDO killall -9 adbd 2>/dev/null
    grep -q " $FFS " /proc/mounts && $SUDO umount "$FFS" 2>/dev/null
    if [ -d "$AG" ]; then
        $SUDO sh -c "
            cd $AG
            rm -f configs/c.1/ffs.adb
            rmdir configs/c.1/strings/0x409 configs/c.1 functions/ffs.adb strings/0x409
            cd .. && rmdir usbadb
        " 2>/dev/null
    fi
    rm -f "$STATE.adb"
}

adb_up() {
    local udc g step="" err=""
    adb_active && { say "ADB is already on."; adb_hint; return 0; }
    command -v adbd >/dev/null 2>&1 || { say "No adbd on this firmware."; return 1; }
    udc_ready || return 1
    udc=$(ls /sys/class/udc | head -n1)

    # The firmware's own ADB (Knulli: system.usbmode=adb) may already be on.
    for g in /sys/kernel/config/usb_gadget/*/functions/ffs.adb; do
        [ -d "$g" ] || continue
        g=${g%/functions/ffs.adb}
        if [ -n "$($SUDO cat "$g/UDC" 2>/dev/null)" ]; then
            say "ADB is already on (firmware gadget '${g##*/}')."; adb_hint; return 0
        fi
    done

    $SUDO modprobe libcomposite 2>/dev/null
    grep -q ' /sys/kernel/config ' /proc/mounts || $SUDO mount -t configfs none /sys/kernel/config 2>/dev/null
    if ! err=$($SUDO mkdir -p "$AG" 2>&1); then
        say "Could not start ADB: $(printf '%s' "$err" | tail -n1 | sed 's/.*: //') (step: gadget)"
        say "Another USB gadget is set up; turn the firmware's USB mode off and retry."
        return 1
    fi
    local G=$AG   # cfs works in $G
    if cfs gadget "
            echo 0x1d6b > idVendor; echo 0x0104 > idProduct; echo 0x0200 > bcdUSB
            mkdir -p strings/0x409 configs/c.1/strings/0x409 functions/ffs.adb
            echo '$(serial)' > strings/0x409/serialnumber
            echo 'Handheld' > strings/0x409/manufacturer
            echo 'ADB' > strings/0x409/product
            echo 'ADB' > configs/c.1/strings/0x409/configuration
            echo 250 > configs/c.1/MaxPower
            [ -e configs/c.1/ffs.adb ] || ln -s functions/ffs.adb configs/c.1/" \
        && step=functionfs \
        && err=$($SUDO sh -c "mkdir -p $FFS && { grep -q ' $FFS ' /proc/mounts || mount -t functionfs adb $FFS; }" 2>&1) \
        && step=adbd \
        && { pidof adbd >/dev/null 2>&1 || $SUDO sh -c 'cd / && nohup adbd >/dev/null 2>&1 &'; } \
        && { for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do [ -e "$FFS/ep1" ] && break; sleep 0.3; done
             [ -e "$FFS/ep1" ] || { err="adbd did not open $FFS"; false; }; } \
        && cfs bind "echo $udc > UDC"; then
        : > "$STATE.adb"
        say "ADB on (this kernel has no USB network)."
        adb_hint
        return 0
    fi
    say "Could not start ADB: $(printf '%s' "$err" | tail -n1 | sed 's/.*: //') (step: $step)"
    adb_teardown
    return 1
}

# --- Host-side networking for host-only ports (USB Ethernet adapter, phone
# tethering, Prolific host-to-host link cable). The console stays USB host.
HOSTNET_DRVS="r8152 asix ax88179_178a cdc_ether cdc_ncm rndis_host plusb smsc95xx smsc75xx rtl8150"

host_iface() {   # first network interface driven by one of HOSTNET_DRVS
    local n d
    for n in /sys/class/net/*; do
        d=$(basename "$(readlink -f "$n/device/driver" 2>/dev/null)")
        case " $HOSTNET_DRVS " in *" $d "*) echo "${n##*/}"; return 0 ;; esac
    done
    return 1
}

has_ipv4() { ip -4 addr show dev "$1" 2>/dev/null | grep -q 'inet '; }

save_resolv() {
    [ -e "$STATE.resolv" ] || { cat /etc/resolv.conf > "$STATE.resolv" 2>/dev/null || : > "$STATE.resolv"; }
}

# static_link IFACE: no DHCP server; use the fixed subnets and look for a PC.
static_link() {
    local i=$1 gw="" n
    $SUDO ip addr flush dev "$i" 2>/dev/null
    for n in $NETS; do $SUDO ip addr add "$n.2/24" dev "$i" 2>/dev/null; done
    $SUDO ip link set "$i" up

    say "Waiting for the PC..."
    for _ in 1 2 3 4 5 6 7 8; do
        for n in $NETS; do
            ping -c1 -W1 "$n.1" >/dev/null 2>&1 && { gw="$n.1"; break 2; }
        done
    done

    if [ -n "$gw" ]; then
        $SUDO ip route replace default via "$gw" dev "$i" metric 50
        save_resolv
        { echo "nameserver $gw"; echo "nameserver 1.1.1.1"; echo "nameserver 8.8.8.8"; } \
            | $SUDO sh -c 'cat > /etc/resolv.conf' 2>/dev/null
        say "NETWORK on: console ${gw%.1}.2, PC $gw"
    else
        say "NETWORK on: console 192.168.7.2 (PC not answering yet;"
        say "set the PC adapter to 192.168.7.1/24 or enable ICS)"
    fi
}

host_net_on() {
    local i="" d n=0
    i=$(cat "$STATE.host" 2>/dev/null)
    if [ -n "$i" ] && has_ipv4 "$i"; then say "NETWORK is already on ($i)."; return 0; fi
    rm -f "$STATE.host"; i=""
    say "Port is host-only: looking for a USB Ethernet adapter, phone tethering"
    say "or USB link cable..."
    for d in $HOSTNET_DRVS; do $SUDO modprobe "$d" 2>/dev/null; done
    while [ $n -lt 20 ]; do i=$(host_iface) && break; sleep 0.5; n=$((n + 1)); done
    if [ -z "$i" ]; then
        say "Nothing found. Plug in a USB Ethernet adapter (ASIX, AX88179, SMSC or"
        say "CDC-ECM/NCM), turn on USB tethering on a phone, or use a Prolific"
        say "host-to-host link cable, then try again."
        return 1
    fi
    echo "$i" > "$STATE.host"
    $SUDO ip link set "$i" up

    # The firmware's network manager (e.g. connman) may configure it by itself.
    n=0; while [ $n -lt 10 ] && ! has_ipv4 "$i"; do sleep 0.5; n=$((n + 1)); done
    if ! has_ipv4 "$i"; then
        save_resolv
        if command -v udhcpc >/dev/null 2>&1; then
            $SUDO udhcpc -i "$i" -n -q -t 4 -T 2 >/dev/null 2>&1
        elif command -v dhclient >/dev/null 2>&1; then
            $SUDO timeout 12 dhclient -1 "$i" >/dev/null 2>&1
        fi
    fi
    if has_ipv4 "$i"; then
        say "NETWORK on ($i via $(basename "$(readlink -f "/sys/class/net/$i/device/driver")")):"
        say "  $(ip -4 -o addr show dev "$i" | awk '{printf "%s ", $4}')"
        return 0
    fi
    say "No DHCP on $i: direct cable to a PC?"
    static_link "$i"
}

host_net_off() {
    local i; i=$(cat "$STATE.host" 2>/dev/null)
    rm -f "$STATE.host"
    [ -n "$i" ] || return 0
    $SUDO pkill -f "udhcpc -i $i" 2>/dev/null
    $SUDO dhclient -r "$i" >/dev/null 2>&1
    $SUDO ip route del default dev "$i" 2>/dev/null
    $SUDO ip addr flush dev "$i" 2>/dev/null
    $SUDO ip link set "$i" down 2>/dev/null
}

net_on() {
    if adb_active; then say "ADB is already on."; adb_hint; return 0; fi
    if [ -s "$STATE.host" ] || host_only; then host_net_on; return; fi
    if no_usbnet; then
        say "This kernel has no USB network gadget (no g_ether, and RNDIS, NCM and ECM"
        say "are all off in its config). USB networking needs a firmware/kernel built with"
        say "CONFIG_USB_CONFIGFS_NCM or CONFIG_USB_CONFIGFS_RNDIS (or CONFIG_USB_ETH)."
        command -v adbd >/dev/null 2>&1 || return 1
        say "Starting ADB instead."
        adb_up; return
    fi
    if ! gadget_up; then
        # Kernel config was unreadable, but configfs showed no network function.
        [ -n "$NO_NETFUNC" ] && command -v adbd >/dev/null 2>&1 || return 1
        say "Starting ADB instead."
        adb_up; return
    fi
    static_link "$(iface)"
}

charge_on() {
    local i
    if [ -s "$STATE.host" ]; then
        host_net_off
    fi
    i=$(iface)
    if [ -n "$i" ]; then
        $SUDO ip route del default dev "$i" 2>/dev/null
        $SUDO ip addr flush dev "$i" 2>/dev/null
        $SUDO ip link set "$i" down 2>/dev/null
    fi
    gadget_down
    fw_restore
    adb_active && adb_teardown
    if [ -f "$STATE.resolv" ]; then
        $SUDO sh -c "cat '$STATE.resolv' > /etc/resolv.conf" 2>/dev/null
        rm -f "$STATE.resolv"
    fi
    say "CHARGE only: USB network/ADB off."
}

status() {
    if is_up; then
        say "NETWORK: $(iface) $(ip -4 -o addr show dev "$(iface)" | awk '{printf "%s ", $4}')"
        ip route | awk '/^default/ && /'"$(iface)"'/ {print "[usbnet] gateway " $3}'
    elif adb_active; then
        say "ADB on (no USB network on this kernel)"
    else
        say "CHARGE (USB network off)"
    fi
    [ -s "$STATE.host" ] || has_udc || no_udc_hint
}

case "${1:-toggle}" in
    net|network|on) net_on ;;
    charge|off)     charge_on ;;
    status)         status ;;
    adb)            adb_up ;;
    toggle)         if is_up || adb_active; then charge_on; else net_on; fi ;;
    *) echo "usage: $0 [net|charge|adb|status]"; exit 2 ;;
esac
rc=$?
[ -z "$SSH_CONNECTION" ] && [ ! -t 0 ] && sleep 3
exit $rc
