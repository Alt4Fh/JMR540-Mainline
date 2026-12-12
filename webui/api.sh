#!/bin/sh
# Lightweight CGI API for JMR540 Wi-Fi, LTE, and Bluetooth Web UI
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

emit_json() {
    len=$(printf '%s\n' "$1" | wc -c)
    printf 'Content-Type: application/json\r\nCache-Control: no-store\r\nContent-Length: %s\r\n\r\n%s\n' "$len" "$1"
    exit 0
}

BODY=""
if [ "${REQUEST_METHOD:-GET}" = "POST" ]; then
    CL="${CONTENT_LENGTH:-0}"
    case "$CL" in
        ''|*[!0-9]*) CL=0 ;;
    esac
    if [ "$CL" -gt 0 ] && [ "$CL" -le 16384 ]; then
        BODY="$(dd bs=1 count="$CL" 2>/dev/null)"
    fi
fi

RAW="${QUERY_STRING:-}"
[ -n "$BODY" ] && RAW="${RAW}&${BODY}"

get_param() {
    printf '%s' "$RAW" | awk -v k="$1" '
    function h(c, p) {
        p = index("0123456789ABCDEF", toupper(c))
        return p ? p - 1 : 0
    }
    BEGIN { RS="&"; val="" }
    {
        eq = index($0, "=")
        if (eq > 0 && substr($0, 1, eq - 1) == k) {
            v = substr($0, eq + 1)
            gsub(/\+/, " ", v)
            out = ""
            while (match(v, /%[0-9A-Fa-f][0-9A-Fa-f]/)) {
                out = out substr(v, 1, RSTART - 1) sprintf("%c", h(substr(v, RSTART + 1, 1)) * 16 + h(substr(v, RSTART + 2, 1)))
                v = substr(v, RSTART + 3)
            }
            out = out v
            gsub(/[\r\n]/, "", out)
            val = out
        }
    }
    END { printf "%s", val }'
}

jstr() {
    printf '%s' "$1" | awk 'BEGIN{ORS=""} {
        if (NR > 1) printf "\\n"
        gsub(/\\/, "\\\\")
        gsub(/"/, "\\\"")
        gsub(/\r/, "")
        gsub(/\t/, "\\t")
        printf "%s", $0
    }'
}

shq() {
    printf '%s' "$1" | sed "s/'/'\\\\''/g"
}

valid_mac() {
    printf '%s' "$1" | grep -Eq '^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$'
}

json_err() {
    emit_json "$(printf '{"ok":false,"error":"%s"}' "$(jstr "$1")")"
}

json_ok() {
    emit_json "$(printf '{"ok":true,"msg":"%s"}' "$(jstr "$1")")"
}

read_sys() {
    cat "$1" 2>/dev/null | tr -d '\r\n'
}

get_batt_json() {
    vbat=""; pct=""; temp=""; usb_in="unknown"; chg="unknown"
    for iio in /sys/bus/iio/devices/iio:device*; do
        [ -d "$iio" ] || continue
        vsys_uv="$(read_sys "$iio/in_voltage7_input")"
        raw6="$(read_sys "$iio/in_voltage6_raw")"
        raw7="$(read_sys "$iio/in_voltage7_raw")"
        raw14="$(read_sys "$iio/in_voltage14_raw")"
        die_mc="$(read_sys "$iio/in_temp8_input")"
        if [ -n "$vsys_uv" ]; then
            eval "$(awk -v vs="$vsys_uv" -v r6="${raw6:-0}" -v r7="${raw7:-0}" -v r14="${raw14:-0}" -v dt="${die_mc:-0}" 'BEGIN {
                vb_uv = vs;
                if (r6 > r14 && r7 > r14) vb_uv = vs * (r6 - r14) / (r7 - r14);
                vb_mv = vb_uv / 1000.0;
                if (vb_mv <= 3300) p = 0; else if (vb_mv >= 4200) p = 100;
                else p = int((vb_mv - 3300) * 100 / 900);
                printf "vbat=%.2fV; pct=%d;", vb_mv/1000.0, p;
                if (dt != 0) printf " temp=%.1fC;", dt/1000.0;
            }')"
            break
        fi
    done
    if [ -e /dev/i2c-0 ] && command -v i2cget >/dev/null 2>&1; then
        irq_e="$(i2cget -f -y 0 0x57 0x39 2>/dev/null || true)"
        stat_c="$(i2cget -f -y 0 0x57 0x3d 2>/dev/null || true)"
        if [ -n "$irq_e" ] && [ -n "$stat_c" ]; then
            ie=$((irq_e)); sc=$((stat_c))
            if [ $((ie & 0x01)) -eq 0 ]; then usb_in="USB"; on_usb=1; else usb_in="Battery"; on_usb=0; fi
            cm=$(( (sc & 0x06) >> 1 ))
            case "$cm" in
                0) [ "$on_usb" -eq 0 ] && chg="Discharging" || chg="Not charging" ;;
                1) chg="Pre-charging" ;;
                2) chg="Charging" ;;
                3) chg="Taper" ;;
            esac
            [ $((sc & 0x20)) -ne 0 ] && chg="Full"
        fi
    fi
    printf '{"vbat":"%s","pct":"%s","temp":"%s","power":"%s","state":"%s"}' \
        "$(jstr "$vbat")" "$(jstr "$pct")" "$(jstr "$temp")" "$(jstr "$usb_in")" "$(jstr "$chg")"
}

cmd_status() {
    # Memory & uptime
    eval "$(awk '/MemTotal:/{t=$2} /MemAvailable:/{a=$2} /MemFree:/{f=$2} END{printf "mem_tot=%d; mem_avail=%d; mem_used=%d;", int(t/1024), int(a/1024), int((t-a)/1024)}' /proc/meminfo)"
    up_s="$(cut -d. -f1 /proc/uptime 2>/dev/null || echo 0)"
    host_n="$(hostname 2>/dev/null || echo jmr540)"

    # Wi-Fi config & live
    WIFI_MODE="repeater"; STA_SSID=""; STA_PASS=""; AP_SSID="JMR540-Extender"; AP_PASS="12345678"; AP_CHAN="1"; AP_CIDR="192.168.10.1/24"
    [ -f /etc/conf.d/jmr-wifi ] && . /etc/conf.d/jmr-wifi
    wpa_st="$(wpa_cli -i wlan0 status 2>/dev/null || true)"
    sta_state="$(printf '%s\n' "$wpa_st" | sed -n 's/^wpa_state=//p' | head -n1)"
    sta_cur_ssid="$(printf '%s\n' "$wpa_st" | sed -n 's/^ssid=//p' | head -n1)"
    sta_ip="$(ip -4 -o addr show dev wlan0 2>/dev/null | awk '{print $4}' | head -n1)"
    sta_link="$(iw dev wlan0 link 2>/dev/null || true)"
    sta_sig="$(printf '%s\n' "$sta_link" | awk '/signal:/{print $2 " " $3; exit}')"
    sta_freq="$(printf '%s\n' "$sta_link" | awk '/freq:/{print int($2); exit}')"

    ap_if=""
    if ip link show ap0 >/dev/null 2>&1; then
        ap_if="ap0"
    elif pgrep -x hostapd >/dev/null 2>&1; then
        ap_if="wlan0"
    fi
    ap_ip=""
    ap_cur_chan=""
    ap_cur_ssid=""
    ap_clients="[]"
    if [ -n "$ap_if" ]; then
        ap_ip="$(ip -4 -o addr show dev "$ap_if" 2>/dev/null | awk '{print $4}' | head -n1)"
        ap_info="$(iw dev "$ap_if" info 2>/dev/null || true)"
        ap_cur_ssid="$(printf '%s\n' "$ap_info" | sed -n 's/^[[:space:]]*ssid //p' | head -n1)"
        ap_cur_chan="$(printf '%s\n' "$ap_info" | sed -n 's/^[[:space:]]*channel \([0-9]*\).*/\1/p' | head -n1)"
        st_macs="$(iw dev "$ap_if" station dump 2>/dev/null | awk '/^Station /{print tolower($2)}')"
        ap_clients="["
        first=1
        for m in $st_macs; do
            lease="$(awk -v mac="$m" 'tolower($2)==mac {print $3 "|" $4; exit}' /var/lib/misc/dnsmasq.leases 2>/dev/null)"
            cip="${lease%%|*}"; cname="${lease#*|}"
            [ "$first" -eq 0 ] && ap_clients="${ap_clients},"
            first=0
            ap_clients="${ap_clients}{\"mac\":\"$(jstr "$m")\",\"ip\":\"$(jstr "$cip")\",\"name\":\"$(jstr "$cname")\"}"
        done
        ap_clients="${ap_clients}]"
    fi
    wifi_log="$(tail -n 15 /var/log/jmr-wifi.log 2>/dev/null || true)"

    # LTE config & live
    LTE_APN="auto"
    [ -f /etc/conf.d/jmr-lte ] && . /etc/conf.d/jmr-lte
    modem_st="$(read_sys /sys/class/remoteproc/remoteproc0/state)"
    [ -z "$modem_st" ] && modem_st="unavailable"
    wwan_ip="$(ip -4 -o addr show dev wwan0 2>/dev/null | awk '{print $4}' | head -n1)"
    wds_up=0
    [ -f /run/lte-wds.pid ] && kill -0 "$(cat /run/lte-wds.pid 2>/dev/null)" 2>/dev/null && wds_up=1
    sim_st=""; reg_st=""; ps_st=""; plmn=""; rat=""; rssi=""; rsrp=""; snr=""
    if [ "$modem_st" = "running" ]; then
        card="$(timeout 2 qmicli -d qrtr://3 -p --uim-get-card-status 2>/dev/null || true)"
        sim_st="$(printf '%s\n' "$card" | sed -n "s/.*Card state: '\([^']*\)'.*/\1/p" | head -n1)"
        serv="$(timeout 2 qmicli -d qrtr://3 -p --nas-get-serving-system 2>/dev/null || true)"
        reg_st="$(printf '%s\n' "$serv" | sed -n "s/.*Registration state: '\([^']*\)'.*/\1/p" | head -n1)"
        ps_st="$(printf '%s\n' "$serv" | sed -n "s/.*PS: '\([^']*\)'.*/\1/p" | head -n1)"
        mcc="$(printf '%s\n' "$serv" | sed -n "s/.*MCC: '\([^']*\)'.*/\1/p" | head -n1)"
        mnc="$(printf '%s\n' "$serv" | sed -n "s/.*MNC: '\([^']*\)'.*/\1/p" | head -n1)"
        [ -n "$mcc" ] && plmn="${mcc}-${mnc}"
        rat="$(printf '%s\n' "$serv" | sed -n "s/^[[:space:]]*\[0\]: '\([^']*\)'.*/\1/p" | head -n1)"
        sig="$(timeout 2 qmicli -d qrtr://3 -p --nas-get-signal-strength 2>/dev/null || true)"
        rssi="$(printf '%s\n' "$sig" | awk "/^Current:/{f=1;next} f&&/Network/{sub(/.*: '/,\"\"); sub(/'.*/,\"\"); print; exit}")"
        rsrp="$(printf '%s\n' "$sig" | awk "/^RSRP:/{f=1;next} f&&/Network/{sub(/.*: '/,\"\"); sub(/'.*/,\"\"); print; exit}")"
        snr="$(printf '%s\n' "$sig" | awk "/^SNR:/{f=1;next} f&&/Network/{sub(/.*: '/,\"\"); sub(/'.*/,\"\"); print; exit}")"
    fi
    lte_log="$(tail -n 15 /var/log/jmr-lte.log 2>/dev/null || true)"

    # Bluetooth & Audio
    bt_run=0; pgrep -x bluetoothd >/dev/null 2>&1 && bt_run=1
    ba_run=0; pgrep -x bluealsad >/dev/null 2>&1 && ba_run=1
    bt_addr=""; bt_name=""; bt_pwr="no"; bt_pair="no"; bt_disc="no"
    bt_devs="[]"
    if [ "$bt_run" -eq 1 ]; then
        bshow="$(timeout 2 bluetoothctl show 2>/dev/null || true)"
        bt_addr="$(printf '%s\n' "$bshow" | awk '/^Controller /{print $2; exit}')"
        bt_name="$(printf '%s\n' "$bshow" | sed -n 's/^[[:space:]]*Name: //p' | head -n1)"
        bt_pwr="$(printf '%s\n' "$bshow" | sed -n 's/^[[:space:]]*Powered: //p' | head -n1)"
        bt_pair="$(printf '%s\n' "$bshow" | sed -n 's/^[[:space:]]*Pairable: //p' | head -n1)"
        bt_disc="$(printf '%s\n' "$bshow" | sed -n 's/^[[:space:]]*Discoverable: //p' | head -n1)"
        bt_devs="["
        first=1
        for mac in $(timeout 2 bluetoothctl devices 2>/dev/null | awk '/^Device /{print $2}'); do
            valid_mac "$mac" || continue
            dinf="$(timeout 2 bluetoothctl info "$mac" 2>/dev/null || true)"
            dname="$(printf '%s\n' "$dinf" | sed -n 's/^[[:space:]]*Name: //p' | head -n1)"
            [ -z "$dname" ] && dname="$(printf '%s\n' "$dinf" | sed -n 's/^[[:space:]]*Alias: //p' | head -n1)"
            dicon="$(printf '%s\n' "$dinf" | sed -n 's/^[[:space:]]*Icon: //p' | head -n1)"
            dpair="$(printf '%s\n' "$dinf" | sed -n 's/^[[:space:]]*Paired: //p' | head -n1)"
            dbond="$(printf '%s\n' "$dinf" | sed -n 's/^[[:space:]]*Bonded: //p' | head -n1)"
            dtrust="$(printf '%s\n' "$dinf" | sed -n 's/^[[:space:]]*Trusted: //p' | head -n1)"
            dconn="$(printf '%s\n' "$dinf" | sed -n 's/^[[:space:]]*Connected: //p' | head -n1)"
            dbredr="$(printf '%s\n' "$dinf" | sed -n 's/^[[:space:]]*BREDR.Connected: //p' | head -n1)"
            da2dp=0
            printf '%s\n' "$dinf" | grep -q "0000110b-" && da2dp=1
            [ "$first" -eq 0 ] && bt_devs="${bt_devs},"
            first=0
            bt_devs="${bt_devs}{\"mac\":\"$(jstr "$mac")\",\"name\":\"$(jstr "$dname")\",\"icon\":\"$(jstr "$dicon")\",\"paired\":\"$(jstr "$dpair")\",\"bonded\":\"$(jstr "$dbond")\",\"trusted\":\"$(jstr "$dtrust")\",\"connected\":\"$(jstr "$dconn")\",\"bredr\":\"$(jstr "$dbredr")\",\"a2dp\":$da2dp}"
        done
        bt_devs="${bt_devs}]"
    fi

    ba_pcm=""; ba_codec=""; ba_running=""; ba_vol=""; ba_mute=""
    if [ "$ba_run" -eq 1 ]; then
        ba_pcm="$(timeout 2 bluealsactl list-pcms 2>/dev/null | grep '/a2dpsrc/sink' | head -n1)"
        if [ -n "$ba_pcm" ]; then
            bainf="$(timeout 2 bluealsactl info "$ba_pcm" 2>/dev/null || true)"
            ba_codec="$(printf '%s\n' "$bainf" | sed -n 's/^Selected codec: //p' | head -n1)"
            ba_running="$(printf '%s\n' "$bainf" | sed -n 's/^Running: //p' | head -n1)"
            ba_vol="$(printf '%s\n' "$bainf" | awk '/^Volume:/{print $2; exit}')"
            ba_mute="$(printf '%s\n' "$bainf" | awk '/^Mute:/{print $2; exit}')"
        fi
    fi

    play_file=""
    play_pid="$(pgrep -x mpg123 2>/dev/null | head -n1 || true)"
    [ -z "$play_pid" ] && play_pid="$(pgrep -x aplay 2>/dev/null | head -n1 || true)"
    if [ -n "$play_pid" ] && [ -r "/proc/$play_pid/cmdline" ]; then
        play_file="$(tr '\0' '\n' < "/proc/$play_pid/cmdline" 2>/dev/null | awk '/\/data\//{sub(/^.*\//,""); print; exit}')"
    fi
    tracks="["
    first=1
    for tf in /data/*.mp3 /data/*.wav /data/*.MP3 /data/*.WAV; do
        [ -f "$tf" ] || continue
        bn="$(basename "$tf")"
        [ "$first" -eq 0 ] && tracks="${tracks},"
        first=0
        tracks="${tracks}\"$(jstr "$bn")\""
    done
    tracks="${tracks}]"

    emit_json "$(
    printf '{'
    printf '"ok":true,'
    LED_MODE="normal"; [ -f /etc/jmr-leds.conf ] && . /etc/jmr-leds.conf
    led_sum="$(cat /tmp/jmr-leds/summary 2>/dev/null || true)"
    printf '"sys":{"host":"%s","uptime":%d,"mem_tot":%d,"mem_used":%d,"mem_avail":%d,"led_mode":"%s","led_sum":"%s","batt":%s},' \
        "$(jstr "$host_n")" "$up_s" "$mem_tot" "$mem_used" "$mem_avail" "$(jstr "$LED_MODE")" "$(jstr "$led_sum")" "$(get_batt_json)"
    printf '"wifi":{"cfg_mode":"%s","cfg_sta_ssid":"%s","cfg_sta_pass":"%s","cfg_ap_ssid":"%s","cfg_ap_pass":"%s","cfg_ap_chan":"%s","cfg_ap_cidr":"%s","sta_state":"%s","sta_ssid":"%s","sta_ip":"%s","sta_sig":"%s","sta_freq":"%s","ap_if":"%s","ap_ssid":"%s","ap_ip":"%s","ap_chan":"%s","clients":%s,"log":"%s"},' \
        "$(jstr "$WIFI_MODE")" "$(jstr "$STA_SSID")" "$(jstr "$STA_PASS")" "$(jstr "$AP_SSID")" "$(jstr "$AP_PASS")" "$(jstr "$AP_CHAN")" "$(jstr "$AP_CIDR")" \
        "$(jstr "$sta_state")" "$(jstr "$sta_cur_ssid")" "$(jstr "$sta_ip")" "$(jstr "$sta_sig")" "$(jstr "$sta_freq")" \
        "$(jstr "$ap_if")" "$(jstr "$ap_cur_ssid")" "$(jstr "$ap_ip")" "$(jstr "$ap_cur_chan")" "$ap_clients" "$(jstr "$wifi_log")"
    printf '"lte":{"cfg_apn":"%s","modem":"%s","wwan_ip":"%s","wds_up":%d,"sim":"%s","reg":"%s","ps":"%s","plmn":"%s","rat":"%s","rssi":"%s","rsrp":"%s","snr":"%s","log":"%s"},' \
        "$(jstr "$LTE_APN")" "$(jstr "$modem_st")" "$(jstr "$wwan_ip")" "$wds_up" \
        "$(jstr "$sim_st")" "$(jstr "$reg_st")" "$(jstr "$ps_st")" "$(jstr "$plmn")" "$(jstr "$rat")" \
        "$(jstr "$rssi")" "$(jstr "$rsrp")" "$(jstr "$snr")" "$(jstr "$lte_log")"
    printf '"bt":{"svc":%d,"ba_svc":%d,"addr":"%s","name":"%s","powered":"%s","pairable":"%s","discoverable":"%s","devices":%s,"pcm":"%s","codec":"%s","running":"%s","vol":"%s","mute":"%s","playing":"%s","tracks":%s}' \
        "$bt_run" "$ba_run" "$(jstr "$bt_addr")" "$(jstr "$bt_name")" "$(jstr "$bt_pwr")" "$(jstr "$bt_pair")" "$(jstr "$bt_disc")" "$bt_devs" \
        "$(jstr "$ba_pcm")" "$(jstr "$ba_codec")" "$(jstr "$ba_running")" "$(jstr "$ba_vol")" "$(jstr "$ba_mute")" "$(jstr "$play_file")" "$tracks"
    printf '}'
    )"
}

cmd_wifi_scan() {
    scan_if="wlan0"
    ip link show "$scan_if" 2>/dev/null | grep -q "UP" || json_err "wlan0 interface is down; start Wi-Fi first to scan"
    out="$(timeout 8 iw dev "$scan_if" scan 2>&1)" || {
        # Fallback to wpa_cli cache if driver busy
        if wpa_cli -i wlan0 status >/dev/null 2>&1; then
            nets="$(wpa_cli -i wlan0 scan_results 2>/dev/null | awk -F'\t' 'NR>1 && $5!="" {
                s=$5; sec=$4;
                gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s);
                gsub(/\\/, "\\\\", sec); gsub(/"/, "\\\"", sec);
                ch = ($2>=2412 && $2<=2472) ? int(($2-2407)/5) : $2;
                printf "{\"ssid\":\"%s\",\"sig\":%d,\"chan\":%d,\"sec\":\"%s\"}\n", s, $3, ch, sec
            }' | paste -sd, -)"
            emit_json "$(printf '{"ok":true,"nets":[%s]}' "$nets")"
        fi
        json_err "Wi-Fi scan failed: $out"
    }
    nets="$(printf '%s\n' "$out" | awk '
    function flush() {
        if (ssid != "" && substr(ssid,1,4) != "\\x00") {
            gsub(/\\/, "\\\\", ssid); gsub(/"/, "\\\"", ssid)
            if (!(ssid in best) || sig > best[ssid]) {
                best[ssid] = sig
                row[ssid] = sprintf("{\"ssid\":\"%s\",\"sig\":%d,\"chan\":%d,\"sec\":\"%s\"}", ssid, sig, chan, sec)
            }
        }
        ssid=""; sig=-99; chan=0; sec="Open"
    }
    /^BSS / { flush(); next }
    /^[[:space:]]*SSID: / { ssid = substr($0, index($0,"SSID: ")+6); next }
    /^[[:space:]]*signal: / { sig = int($2); next }
    /^[[:space:]]*freq: / { f = int($2); chan = (f>=2412 && f<=2472) ? int((f-2407)/5) : f; next }
    /^[[:space:]]*RSN:/ { sec = "WPA2/3"; next }
    /^[[:space:]]*WPA:/ { if (sec=="Open") sec = "WPA"; next }
    END {
        flush()
        n = 0
        for (k in row) {
            if (n > 0) printf ","
            printf "%s", row[k]
            n++
        }
    }')"
    emit_json "$(printf '{"ok":true,"nets":[%s]}' "$nets")"
}

cmd_wifi_save() {
    mode="$(get_param mode)"
    sta_ssid="$(get_param sta_ssid)"
    sta_pass="$(get_param sta_pass)"
    ap_ssid="$(get_param ap_ssid)"
    ap_pass="$(get_param ap_pass)"
    ap_chan="$(get_param ap_chan)"
    ap_cidr="$(get_param ap_cidr)"
    apply="$(get_param apply)"

    case "$mode" in
        repeater|sta|ap|off) ;;
        *) json_err "Invalid mode" ;;
    esac
    case "$ap_chan" in
        ''|*[!0-9]*) ap_chan="1" ;;
        *) [ "$ap_chan" -lt 1 ] || [ "$ap_chan" -gt 13 ] && json_err "Channel must be 1..13" ;;
    esac
    [ -z "$ap_ssid" ] && ap_ssid="JMR540-Extender"
    [ -n "$ap_pass" ] && [ "${#ap_pass}" -lt 8 ] && json_err "AP password must be at least 8 characters"
    [ -z "$ap_cidr" ] && ap_cidr="192.168.10.1/24"
    printf '%s' "$ap_cidr" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$' || json_err "Invalid AP CIDR (use e.g. 192.168.10.1/24)"

    {
        printf "# Wi-Fi startup mode for OpenRC jmr-wifi service\n"
        printf "WIFI_MODE='%s'\n" "$(shq "$mode")"
        printf "STA_SSID='%s'\n" "$(shq "$sta_ssid")"
        printf "STA_PASS='%s'\n" "$(shq "$sta_pass")"
        printf "AP_SSID='%s'\n" "$(shq "$ap_ssid")"
        printf "AP_PASS='%s'\n" "$(shq "$ap_pass")"
        printf "AP_CHAN='%s'\n" "$(shq "$ap_chan")"
        printf "AP_CIDR='%s'\n" "$(shq "$ap_cidr")"
    } > /etc/conf.d/jmr-wifi || json_err "Failed to write /etc/conf.d/jmr-wifi"

    if [ "$apply" = "1" ]; then
        ( sleep 1; /sbin/jmr-wifi auto >/var/log/jmr-wifi.log 2>&1 ) </dev/null >/dev/null 2>&1 &
        json_ok "Wi-Fi saved; applying '$mode' in background (reconnect if AP changed)."
    fi
    json_ok "Wi-Fi configuration saved."
}

cmd_wifi_act() {
    act="$(get_param act)"
    case "$act" in
        restart)
            ( sleep 1; /sbin/jmr-wifi auto >/var/log/jmr-wifi.log 2>&1 ) </dev/null >/dev/null 2>&1 &
            json_ok "Wi-Fi restart queued."
            ;;
        stop)
            ( sleep 1; /sbin/jmr-wifi stop >/var/log/jmr-wifi.log 2>&1 ) </dev/null >/dev/null 2>&1 &
            json_ok "Wi-Fi stop queued."
            ;;
        *) json_err "Unknown Wi-Fi action" ;;
    esac
}

cmd_lte_save() {
    apn="$(get_param apn)"
    [ -z "$apn" ] && apn="auto"
    printf '%s' "$apn" | grep -Eq '^[A-Za-z0-9._-]+$' || json_err "Invalid APN characters"
    printf 'LTE_APN=\x27%s\x27\n' "$(shq "$apn")" > /etc/conf.d/jmr-lte || json_err "Failed to write /etc/conf.d/jmr-lte"
    json_ok "LTE APN saved as '$apn'."
}

cmd_lte_act() {
    act="$(get_param act)"
    case "$act" in
        up)
            LTE_APN="auto"
            [ -f /etc/conf.d/jmr-lte ] && . /etc/conf.d/jmr-lte
            if [ "$LTE_APN" = "auto" ] || [ -z "$LTE_APN" ]; then
                ( /usr/sbin/jmr-lte-boot </dev/null >/dev/null 2>&1 ) &
            else
                ( /usr/sbin/lte-up "$LTE_APN" >>/var/log/jmr-lte.log 2>&1 ) </dev/null >/dev/null 2>&1 &
            fi
            json_ok "LTE connection sequence started in background."
            ;;
        down)
            out="$(/usr/sbin/lte-down 2>&1)" || json_err "$out"
            json_ok "LTE disconnected."
            ;;
        sim_on)
            timeout 3 qmicli -d qrtr://3 -p --uim-sim-power-on=1 >/dev/null 2>&1 || json_err "SIM power-on command failed"
            json_ok "Requested SIM slot power-on."
            ;;
        modem_start)
            ( /usr/sbin/jmr-lte-boot </dev/null >/dev/null 2>&1 ) &
            json_ok "LTE modem boot started in background."
            ;;
        modem_stop)
            /usr/sbin/lte-down >/dev/null 2>&1 || true
            if [ -e /sys/class/remoteproc/remoteproc0/state ]; then
                echo stop > /sys/class/remoteproc/remoteproc0/state 2>/dev/null || json_err "Failed to stop remoteproc0"
            fi
            json_ok "LTE modem stopped."
            ;;
        *) json_err "Unknown LTE action" ;;
    esac
}

cmd_bt_ctrl() {
    act="$(get_param act)"
    case "$act" in
        power_on)
            out="$(timeout 10 bluetoothctl power on 2>&1 | tr '\r' '\n')"
            if printf '%s\n' "$out" | grep -q "Changing power on succeeded"; then
                json_ok "Bluetooth turned on."
            fi
            timeout 2 bluetoothctl show 2>/dev/null | grep -q "Powered: yes" && json_ok "Bluetooth turned on."
            json_err "Bluetooth power on failed: $(printf '%s\n' "$out" | tail -n1)"
            ;;
        power_off)
            killall mpg123 aplay 2>/dev/null || true
            out="$(timeout 8 bluetoothctl power off 2>&1 | tr '\r' '\n')"
            if printf '%s\n' "$out" | grep -q "Changing power off succeeded"; then
                json_ok "Bluetooth turned off."
            fi
            timeout 2 bluetoothctl show 2>/dev/null | grep -q "Powered: no" && json_ok "Bluetooth turned off."
            json_err "Bluetooth power off failed: $(printf '%s\n' "$out" | tail -n1)"
            ;;
        disc_on)   timeout 4 bluetoothctl discoverable on >/dev/null 2>&1 && json_ok "Discoverable enabled." ;;
        disc_off)  timeout 4 bluetoothctl discoverable off >/dev/null 2>&1 && json_ok "Discoverable disabled." ;;
        *) json_err "Unknown BT control action" ;;
    esac
    json_err "Bluetooth control command failed"
}

cmd_bt_scan() {
    tr="$(get_param transport)"
    case "$tr" in
        bredr|le) scmd="$tr" ;;
        *) scmd="on" ;;
    esac
    timeout 7 bluetoothctl --timeout 5 scan "$scmd" >/dev/null 2>&1 || true
    json_ok "Bluetooth scan ($scmd) completed."
}

cmd_bt_dev() {
    mac="$(get_param mac)"
    act="$(get_param act)"
    valid_mac "$mac" || json_err "Invalid Bluetooth MAC"
    case "$act" in
        pair)
            out="$(timeout 18 bluetoothctl --timeout 14 --agent NoInputNoOutput pair "$mac" 2>&1 | tr '\r' '\n' | sed '/^[[:space:]]*$/d')"
            if printf '%s\n' "$out" | grep -qE "Pairing successful|Already Exists"; then
                timeout 3 bluetoothctl trust "$mac" >/dev/null 2>&1 || true
                json_ok "Paired & trusted $mac."
            fi
            err="$(printf '%s\n' "$out" | grep -E "Failed|Error|not|timeout" | tail -n1)"
            [ -z "$err" ] && err="$(printf '%s\n' "$out" | tail -n1)"
            json_err "Pair failed: ${err:-timeout}"
            ;;
        connect)
            if timeout 2 bluetoothctl info "$mac" 2>/dev/null | grep -q "Connected: yes"; then
                json_ok "Already connected to $mac."
            fi
            out="$(timeout 18 bluetoothctl --timeout 14 connect "$mac" 2>&1 | tr '\r' '\n' | sed '/^[[:space:]]*$/d')"
            if printf '%s\n' "$out" | grep -q "Connection successful"; then
                json_ok "Connected to $mac."
            fi
            err="$(printf '%s\n' "$out" | grep -E "Failed|Error|not|timeout" | tail -n1)"
            [ -z "$err" ] && err="$(printf '%s\n' "$out" | tail -n1)"
            json_err "Connect failed: ${err:-timeout (device out of range or sleeping)}"
            ;;
        disconnect)
            timeout 6 bluetoothctl disconnect "$mac" >/dev/null 2>&1 || json_err "Disconnect failed"
            json_ok "Disconnected $mac."
            ;;
        trust)
            timeout 3 bluetoothctl trust "$mac" >/dev/null 2>&1 || json_err "Trust failed"
            json_ok "Trusted $mac."
            ;;
        remove)
            timeout 5 bluetoothctl remove "$mac" >/dev/null 2>&1 || json_err "Remove failed"
            json_ok "Removed $mac."
            ;;
        *) json_err "Unknown device action" ;;
    esac
}

cmd_audio_act() {
    act="$(get_param act)"
    case "$act" in
        stop)
            killall mpg123 aplay 2>/dev/null || true
            json_ok "Audio playback stopped."
            ;;
        vol)
            val="$(get_param val)"
            case "$val" in ''|*[!0-9]*) json_err "Invalid volume" ;; esac
            [ "$val" -gt 127 ] && val=127
            pcm="$(timeout 2 bluealsactl list-pcms 2>/dev/null | grep '/a2dpsrc/sink' | head -n1)"
            [ -n "$pcm" ] || json_err "No active Bluetooth A2DP sink"
            out="$(timeout 3 bluealsactl volume "$pcm" "$val" 2>&1)" || json_err "Volume error: $out"
            json_ok "Bluetooth volume set to $val/127."
            ;;
        play)
            file="$(get_param file)"
            bn="$(basename "$file" 2>/dev/null || true)"
            [ -n "$bn" ] && [ -f "/data/$bn" ] || json_err "Audio file not found in /data"
            case "$bn" in
                /*|*..*|*/*) json_err "Invalid file path" ;;
            esac
            pcm="$(timeout 2 bluealsactl list-pcms 2>/dev/null | grep '/a2dpsrc/sink' | head -n1)"
            [ -n "$pcm" ] || json_err "Connect Bluetooth earbuds first"
            mac="$(printf '%s' "$pcm" | sed -n 's|.*/dev_\([0-9A-Fa-f_]*\)/.*|\1|p' | tr '_' ':')"
            killall mpg123 aplay 2>/dev/null || true
            case "$bn" in
                *.wav|*.WAV)
                    nohup aplay -D "bluealsa:DEV=$mac" "/data/$bn" >/tmp/mpg123.log 2>&1 </dev/null &
                    ;;
                *.mp3|*.MP3)
                    nohup mpg123 -o alsa -a "bluealsa:DEV=$mac" "/data/$bn" >/tmp/mpg123.log 2>&1 </dev/null &
                    ;;
                *) json_err "Only .mp3 and .wav supported" ;;
            esac
            sleep 1
            pgrep -x mpg123 >/dev/null 2>&1 || pgrep -x aplay >/dev/null 2>&1 || json_err "Playback exited: $(tail -n 3 /tmp/mpg123.log 2>/dev/null)"
            json_ok "Playing $bn on $mac."
            ;;
        *) json_err "Unknown audio action" ;;
    esac
}

cmd_led_save() {
    mode="$(get_param mode)"
    case "$mode" in
        normal|quiet|off) ;;
        *) json_err "Invalid LED mode" ;;
    esac
    printf 'LED_MODE=%s\n' "$mode" > /etc/jmr-leds.conf || json_err "Failed to write /etc/jmr-leds.conf"
    json_ok "LED mode set to '$mode'."
}

valid_target() {
    printf '%s' "$1" | grep -Eq '^[A-Za-z0-9.:_-]{1,128}$'
}

cmd_rf_status() {
    # Wardrive state
    wd_run=0; wd_sess=""; wd_cyc=0; wd_w=0; wd_l=0; wd_b=0; wd_upd=""
    [ -f /run/jmr-wardrive.pid ] && kill -0 "$(cat /run/jmr-wardrive.pid 2>/dev/null)" 2>/dev/null && wd_run=1
    if [ -f /tmp/jmr-wardrive/state ]; then
        while IFS='=' read -r k v; do
            case "$k" in
                session) wd_sess="$v" ;;
                cycles) wd_cyc="$v" ;;
                wifi_seen) wd_w="$v" ;;
                lte_seen) wd_l="$v" ;;
                bt_seen) wd_b="$v" ;;
                updated) wd_upd="$v" ;;
            esac
        done < /tmp/jmr-wardrive/state
    fi

    # Pcap state
    pc_run=0; pc_file=""; pc_size=0
    if [ -f /run/jmr-pcap.pid ] && kill -0 "$(cat /run/jmr-pcap.pid 2>/dev/null)" 2>/dev/null; then
        pc_run=1
        pc_file="$(cat /run/jmr-pcap.file 2>/dev/null || true)"
        [ -n "$pc_file" ] && [ -f "/data/captures/$pc_file" ] && pc_size="$(wc -c < "/data/captures/$pc_file" 2>/dev/null || echo 0)"
    fi

    # LTE Cells & Band
    band=""; bw=""
    cells="[]"
    if [ "$(cat /sys/class/remoteproc/remoteproc0/state 2>/dev/null)" = "running" ]; then
        rb="$(timeout 2 qmicli -d qrtr://3 -p --nas-get-rf-band-info 2>/dev/null || true)"
        band="$(printf '%s\n' "$rb" | sed -n "s/.*Active Band Class: '\([^']*\)'.*/\1/p" | head -n1)"
        bw="$(printf '%s\n' "$rb" | sed -n "s/.*Bandwidth: '\([^']*\)'.*/\1/p" | head -n1)"
        cl="$(timeout 2 qmicli -d qrtr://3 -p --nas-get-cell-location-info 2>/dev/null || true)"
        cells="$(printf '%s\n' "$cl" | awk '
        function flush() {
            if (pci != "" && pci != "0" && rsrp != "" && rsrp != "0.0") {
                role = (pci == serv_pci && earfcn == serv_earfcn) ? "serving" : "neighbor";
                if (n > 0) printf ",";
                printf "{\"role\":\"%s\",\"plmn\":\"%s\",\"tac\":\"%s\",\"gcid\":\"%s\",\"pci\":\"%s\",\"band\":\"%s\",\"earfcn\":\"%s\",\"rsrp\":\"%s\",\"rsrq\":\"%s\",\"rssi\":\"%s\"}",
                    role, plmn, tac, gcid, pci, band, earfcn, rsrp, rsrq, rssi;
                n++;
            }
            pci=""; rsrp=""; rsrq=""; rssi="";
        }
        BEGIN { n=0; printf "[" }
        /^[[:space:]]*PLMN:/ { match($0, /'\''[0-9]+'\''/); if (RSTART>0) plmn=substr($0,RSTART+1,RLENGTH-2); next }
        /^[[:space:]]*Tracking Area Code:/ { match($0, /'\''[0-9]+'\''/); if (RSTART>0) tac=substr($0,RSTART+1,RLENGTH-2); next }
        /^[[:space:]]*Global Cell ID:/ { match($0, /'\''[0-9]+'\''/); if (RSTART>0) gcid=substr($0,RSTART+1,RLENGTH-2); next }
        /^[[:space:]]*Serving Cell ID:/ { match($0, /'\''[0-9]+'\''/); if (RSTART>0) serv_pci=substr($0,RSTART+1,RLENGTH-2); next }
        /EUTRA Absolute RF Channel Number:/ {
            flush();
            line=$0;
            match(line, /'\''[0-9]+'\''/);
            if (RSTART>0) earfcn=substr(line,RSTART+1,RLENGTH-2);
            band="";
            if (match(line, /\([^)]+\)/)) band=substr(line,RSTART+1,RLENGTH-2);
            if (serv_earfcn == "") serv_earfcn = earfcn;
            next;
        }
        /^[[:space:]]*Cell \[[0-9]+\]:/ { flush(); next }
        /^[[:space:]]*Physical Cell ID:/ { match($0, /'\''[0-9]+'\''/); if (RSTART>0) pci=substr($0,RSTART+1,RLENGTH-2); next }
        /^[[:space:]]*RSRQ:/ { match($0, /'\''[-0-9.]+'\''/); if (RSTART>0) rsrq=substr($0,RSTART+1,RLENGTH-2); next }
        /^[[:space:]]*RSRP:/ { match($0, /'\''[-0-9.]+'\''/); if (RSTART>0) rsrp=substr($0,RSTART+1,RLENGTH-2); next }
        /^[[:space:]]*RSSI:/ { match($0, /'\''[-0-9.]+'\''/); if (RSTART>0) rssi=substr($0,RSTART+1,RLENGTH-2); next }
        END { flush(); printf "]" }')"
    fi

    # Saved files in /data/wardrive and /data/captures
    files="["
    first=1
    for dir in wardrive captures; do
        [ -d "/data/$dir" ] || continue
        for f in $(ls -t "/data/$dir" 2>/dev/null | head -n 40); do
            [ -f "/data/$dir/$f" ] || continue
            sz="$(wc -c < "/data/$dir/$f" 2>/dev/null || echo 0)"
            [ "$first" -eq 0 ] && files="${files},"
            first=0
            files="${files}{\"dir\":\"$dir\",\"name\":\"$(jstr "$f")\",\"size\":$sz}"
        done
    done
    files="${files}]"

    emit_json "$(printf '{"ok":true,"wd":{"running":%d,"session":"%s","cycles":%d,"wifi":%d,"lte":%d,"bt":%d,"updated":"%s"},"pcap":{"running":%d,"file":"%s","size":%d},"lte_rf":{"band":"%s","bw":"%s","cells":%s},"files":%s}' \
        "$wd_run" "$(jstr "$wd_sess")" "${wd_cyc:-0}" "${wd_w:-0}" "${wd_l:-0}" "${wd_b:-0}" "$(jstr "$wd_upd")" \
        "$pc_run" "$(jstr "$pc_file")" "${pc_size:-0}" "$(jstr "$band")" "$(jstr "$bw")" "$cells" "$files")"
}

cmd_wardrive_act() {
    act="$(get_param act)"
    iv="$(get_param interval)"
    case "$iv" in ''|*[!0-9]*) iv=5 ;; esac
    case "$act" in
        start)
            out="$(/usr/sbin/jmr-wardrive start "$iv" 2>&1)" || json_err "$out"
            json_ok "$out"
            ;;
        stop)
            out="$(/usr/sbin/jmr-wardrive stop 2>&1)" || json_err "$out"
            json_ok "$out"
            ;;
        snap)
            out="$(/usr/sbin/jmr-wardrive snap 2>&1)" || json_err "$out"
            json_ok "$out"
            ;;
        *) json_err "Unknown wardrive action" ;;
    esac
}

cmd_pcap_act() {
    act="$(get_param act)"
    case "$act" in
        stop)
            if [ -f /run/jmr-pcap.pid ]; then
                kill "$(cat /run/jmr-pcap.pid 2>/dev/null)" 2>/dev/null || true
                rm -f /run/jmr-pcap.pid /run/jmr-pcap.file
            fi
            killall tcpdump 2>/dev/null || true
            json_ok "Packet capture stopped."
            ;;
        start)
            [ -f /run/jmr-pcap.pid ] && kill -0 "$(cat /run/jmr-pcap.pid 2>/dev/null)" 2>/dev/null && json_err "Capture already running"
            iface="$(get_param iface)"
            case "$iface" in
                wlan0|ap0|wwan0|usb0|any) ;;
                *) json_err "Invalid interface" ;;
            esac
            cnt="$(get_param count)"
            case "$cnt" in ''|*[!0-9]*) cnt=1000 ;; esac
            [ "$cnt" -lt 10 ] && cnt=10
            [ "$cnt" -gt 20000 ] && cnt=20000
            flt="$(get_param filter)"
            if [ -n "$flt" ]; then
                printf '%s' "$flt" | grep -Eq '^[A-Za-z0-9 .:/_-]{1,96}$' || json_err "Invalid BPF filter characters"
            fi
            mkdir -p /data/captures
            fn="cap_${iface}_$(date -u +%Y%m%d_%H%M%S).pcap"
            printf '%s\n' "$fn" > /run/jmr-pcap.file
            if [ -n "$flt" ]; then
                nohup tcpdump -i "$iface" -n -s 256 -c "$cnt" -w "/data/captures/$fn" $flt >/var/log/jmr-pcap.log 2>&1 </dev/null &
            else
                nohup tcpdump -i "$iface" -n -s 256 -c "$cnt" -w "/data/captures/$fn" >/var/log/jmr-pcap.log 2>&1 </dev/null &
            fi
            echo $! > /run/jmr-pcap.pid
            sleep 1
            kill -0 "$(cat /run/jmr-pcap.pid 2>/dev/null)" 2>/dev/null || {
                err="$(tail -n 3 /var/log/jmr-pcap.log 2>/dev/null)"
                rm -f /run/jmr-pcap.pid /run/jmr-pcap.file
                json_err "tcpdump failed: $err"
            }
            json_ok "Capturing up to $cnt packets on $iface -> $fn"
            ;;
        *) json_err "Unknown pcap action" ;;
    esac
}

cmd_rf_dl() {
    dir="$(get_param dir)"
    fn="$(get_param file)"
    case "$dir" in wardrive|captures) ;; *) json_err "Invalid folder" ;; esac
    printf '%s' "$fn" | grep -Eq '^[A-Za-z0-9._-]+$' || json_err "Invalid filename"
    fp="/data/$dir/$fn"
    [ -f "$fp" ] || json_err "File not found"
    sz="$(wc -c < "$fp")"
    printf 'Content-Type: application/octet-stream\r\nContent-Disposition: attachment; filename="%s"\r\nContent-Length: %s\r\n\r\n' "$fn" "$sz"
    cat "$fp"
    exit 0
}

cmd_rf_del() {
    dir="$(get_param dir)"
    fn="$(get_param file)"
    case "$dir" in wardrive|captures) ;; *) json_err "Invalid folder" ;; esac
    printf '%s' "$fn" | grep -Eq '^[A-Za-z0-9._-]+$' || json_err "Invalid filename"
    fp="/data/$dir/$fn"
    [ -f "$fp" ] || json_err "File not found"
    rm -f "$fp" || json_err "Delete failed"
    json_ok "Deleted $fn."
}

cmd_net_diag() {
    tool="$(get_param tool)"
    tgt="$(get_param target)"
    case "$tool" in
        ping)
            valid_target "$tgt" || json_err "Invalid target"
            out="$(timeout 10 ping -c 4 -W 2 "$tgt" 2>&1 || true)"
            ;;
        trace)
            valid_target "$tgt" || json_err "Invalid target"
            out="$(timeout 15 traceroute -n -w 2 -m 12 "$tgt" 2>&1 || true)"
            ;;
        dns)
            valid_target "$tgt" || json_err "Invalid domain"
            out="$(printf '=== Local Adblock DNS (192.168.10.1) ===\n%s\n=== Direct Cloudflare (1.1.1.1) ===\n%s\n' \
                "$(timeout 4 nslookup "$tgt" 192.168.10.1 2>&1 || true)" \
                "$(timeout 4 nslookup "$tgt" 1.1.1.1 2>&1 || true)")"
            ;;
        neigh)
            out="$(ip neigh show 2>&1)"
            ;;
        ifstat)
            out="$(ip -s -h link show 2>&1)"
            ;;
        *) json_err "Unknown diagnostic tool" ;;
    esac
    emit_json "$(printf '{"ok":true,"out":"%s"}' "$(jstr "$out")")"
}

OP="$(get_param op)"
case "$OP" in
    status)       cmd_status ;;
    wifi_scan)    cmd_wifi_scan ;;
    wifi_save)    cmd_wifi_save ;;
    wifi_act)     cmd_wifi_act ;;
    lte_save)     cmd_lte_save ;;
    lte_act)      cmd_lte_act ;;
    bt_ctrl)      cmd_bt_ctrl ;;
    bt_scan)      cmd_bt_scan ;;
    bt_dev)       cmd_bt_dev ;;
    audio_act)    cmd_audio_act ;;
    led_save)     cmd_led_save ;;
    rf_status)    cmd_rf_status ;;
    wardrive_act) cmd_wardrive_act ;;
    pcap_act)     cmd_pcap_act ;;
    rf_dl)        cmd_rf_dl ;;
    rf_del)       cmd_rf_del ;;
    net_diag)     cmd_net_diag ;;
    *) json_err "Unknown operation '$OP'" ;;
esac
