#!/bin/sh
# Lightweight CGI API for JMR540 Wi-Fi, LTE, and Bluetooth Web UI
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

emit_json() {
    len=$(printf '%s\n' "$1" | wc -c)
    printf 'Content-Type: application/json\r\nCache-Control: no-store\r\nContent-Length: %s\r\n\r\n%s\n' "$len" "$1"
    exit 0
}

RAW="${QUERY_STRING:-}"
if [ "${REQUEST_METHOD:-GET}" = "POST" ]; then
    case "$RAW" in
        *op=dns_deploy*) ;;
        *)
            CL="${CONTENT_LENGTH:-0}"
            case "$CL" in
                ''|*[!0-9]*) CL=0 ;;
            esac
            if [ "$CL" -gt 0 ] && [ "$CL" -le 16384 ]; then
                BODY="$(dd bs=1 count="$CL" 2>/dev/null)"
                [ -n "$BODY" ] && RAW="${RAW}&${BODY}"
            fi
            ;;
    esac
fi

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

get_param_ml() {
    printf '%s' "$RAW" | awk -v k="$1" '
    function h(c, p) { p = index("0123456789ABCDEF", toupper(c)); return p ? p - 1 : 0 }
    BEGIN { RS="&"; val="" }
    {
        eq = index($0, "=")
        if (eq > 0 && substr($0, 1, eq - 1) == k) {
            v = substr($0, eq + 1); gsub(/\+/, " ", v); out = ""
            while (match(v, /%[0-9A-Fa-f][0-9A-Fa-f]/)) {
                out = out substr(v, 1, RSTART - 1) sprintf("%c", h(substr(v, RSTART + 1, 1)) * 16 + h(substr(v, RSTART + 2, 1)))
                v = substr(v, RSTART + 3)
            }
            out = out v; gsub(/\r/, "", out); val = out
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
    WIFI_MODE="repeater"; STA_SSID=""; STA_PASS=""; STA_CIDR=""; STA_GW=""; AP_SSID="JMR540-Extender"; AP_PASS="12345678"; AP_CHAN="1"; AP_CIDR="192.168.10.1/24"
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
    bt_boot=0
    [ -L /etc/runlevels/default/bluetooth ] && grep -q "^AutoEnable=true" /etc/bluetooth/main.conf 2>/dev/null && bt_boot=1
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
    printf '"wifi":{"cfg_mode":"%s","cfg_sta_ssid":"%s","cfg_sta_pass":"%s","cfg_sta_cidr":"%s","cfg_sta_gw":"%s","cfg_ap_ssid":"%s","cfg_ap_pass":"%s","cfg_ap_chan":"%s","cfg_ap_cidr":"%s","sta_state":"%s","sta_ssid":"%s","sta_ip":"%s","sta_sig":"%s","sta_freq":"%s","ap_if":"%s","ap_ssid":"%s","ap_ip":"%s","ap_chan":"%s","clients":%s,"log":"%s"},' \
        "$(jstr "$WIFI_MODE")" "$(jstr "$STA_SSID")" "$(jstr "$STA_PASS")" "$(jstr "$STA_CIDR")" "$(jstr "$STA_GW")" "$(jstr "$AP_SSID")" "$(jstr "$AP_PASS")" "$(jstr "$AP_CHAN")" "$(jstr "$AP_CIDR")" \
        "$(jstr "$sta_state")" "$(jstr "$sta_cur_ssid")" "$(jstr "$sta_ip")" "$(jstr "$sta_sig")" "$(jstr "$sta_freq")" \
        "$(jstr "$ap_if")" "$(jstr "$ap_cur_ssid")" "$(jstr "$ap_ip")" "$(jstr "$ap_cur_chan")" "$ap_clients" "$(jstr "$wifi_log")"
    printf '"lte":{"cfg_apn":"%s","modem":"%s","wwan_ip":"%s","wds_up":%d,"sim":"%s","reg":"%s","ps":"%s","plmn":"%s","rat":"%s","rssi":"%s","rsrp":"%s","snr":"%s","log":"%s"},' \
        "$(jstr "$LTE_APN")" "$(jstr "$modem_st")" "$(jstr "$wwan_ip")" "$wds_up" \
        "$(jstr "$sim_st")" "$(jstr "$reg_st")" "$(jstr "$ps_st")" "$(jstr "$plmn")" "$(jstr "$rat")" \
        "$(jstr "$rssi")" "$(jstr "$rsrp")" "$(jstr "$snr")" "$(jstr "$lte_log")"
    printf '"bt":{"svc":%d,"ba_svc":%d,"boot":%d,"addr":"%s","name":"%s","powered":"%s","pairable":"%s","discoverable":"%s","devices":%s,"pcm":"%s","codec":"%s","running":"%s","vol":"%s","mute":"%s","playing":"%s","tracks":%s}' \
        "$bt_run" "$ba_run" "$bt_boot" "$(jstr "$bt_addr")" "$(jstr "$bt_name")" "$(jstr "$bt_pwr")" "$(jstr "$bt_pair")" "$(jstr "$bt_disc")" "$bt_devs" \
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
    sta_cidr="$(get_param sta_cidr)"
    sta_gw="$(get_param sta_gw)"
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
    if [ -n "$sta_cidr" ]; then
        case "$sta_cidr" in */*) ;; *) sta_cidr="${sta_cidr}/24" ;; esac
        printf '%s' "$sta_cidr" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$' || json_err "Invalid STA IP/CIDR (e.g. 192.168.31.230/24)"
    fi
    if [ -n "$sta_gw" ]; then
        printf '%s' "$sta_gw" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || json_err "Invalid STA Gateway IP"
    fi
    [ -z "$ap_cidr" ] && ap_cidr="192.168.10.1/24"
    printf '%s' "$ap_cidr" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$' || json_err "Invalid AP CIDR (use e.g. 192.168.10.1/24)"

    {
        printf "# Wi-Fi startup mode for OpenRC jmr-wifi service\n"
        printf "WIFI_MODE='%s'\n" "$(shq "$mode")"
        printf "STA_SSID='%s'\n" "$(shq "$sta_ssid")"
        printf "STA_PASS='%s'\n" "$(shq "$sta_pass")"
        printf "STA_CIDR='%s'\n" "$(shq "$sta_cidr")"
        printf "STA_GW='%s'\n" "$(shq "$sta_gw")"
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
            pgrep -x bluetoothd >/dev/null 2>&1 || { rc-service bluetooth start >/dev/null 2>&1 || true; sleep 1; }
            pgrep -x bluealsad >/dev/null 2>&1 || rc-service bluealsa start >/dev/null 2>&1 || true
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
        boot_on)
            [ -f /etc/bluetooth/main.conf ] && sed -i -E 's/^#?AutoEnable=.*/AutoEnable=true/' /etc/bluetooth/main.conf
            rc-update add bluetooth default >/dev/null 2>&1 || true
            rc-update add bluealsa default >/dev/null 2>&1 || true
            touch /etc/runlevels/default/bluetooth /etc/runlevels/default/bluealsa /etc/init.d/bluetooth /etc/init.d/bluealsa 2>/dev/null || true
            rc-update -u >/dev/null 2>&1 || true
            json_ok "Bluetooth auto-start on boot enabled."
            ;;
        boot_off)
            [ -f /etc/bluetooth/main.conf ] && sed -i -E 's/^#?AutoEnable=.*/AutoEnable=false/' /etc/bluetooth/main.conf
            rc-update del bluetooth default >/dev/null 2>&1 || true
            rc-update del bluealsa default >/dev/null 2>&1 || true
            rc-update -u >/dev/null 2>&1 || true
            json_ok "Bluetooth auto-start on boot disabled."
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

json_lines_arr() {
    out="$(grep -vE '^[[:space:]]*(#|$)' "$1" 2>/dev/null | awk 'BEGIN{printf "["} {if(NR>1)printf ","; gsub(/\\/,"\\\\",$0); gsub(/"/,"\\\"",$0); gsub(/\t/," ",$0); printf "\"%s\"", $0} END{printf "]"}')"
    [ -n "$out" ] && printf '%s' "$out" || printf '[]'
}

cmd_home_status() {
    ADBLOCK_EN="1"; DNS_LAN="1"; DNS_LOG="0"
    [ -f /etc/conf.d/jmr-pihole ] && . /etc/conf.d/jmr-pihole
    if [ -f /tmp/dnsmasq.log ] && [ "$(wc -l < /tmp/dnsmasq.log)" -gt 1500 ]; then
        tail -n 800 /tmp/dnsmasq.log > /tmp/dnsmasq.log.1 2>/dev/null || true
        mv -f /tmp/dnsmasq.log.1 /tmp/dnsmasq.log 2>/dev/null || true
        [ -f /var/run/dnsmasq.pid ] && kill -USR2 "$(cat /var/run/dnsmasq.pid 2>/dev/null)" 2>/dev/null || true
    fi
    rules="$(wc -l < /etc/dnsmasq.adblock.conf 2>/dev/null || echo 0)"
    dm_run=0; pgrep -x dnsmasq >/dev/null 2>&1 && dm_run=1

    # Parse dnsmasq query log stats
    eval "$(awk '
    / query\[/{tot++}
    / config .* is NXDOMAIN$/{blk++; dom[$6]++}
    END{printf "q_tot=%d; q_blk=%d;", tot+0, blk+0}' /tmp/dnsmasq.log 2>/dev/null || echo "q_tot=0; q_blk=0;")"
    pct=0
    [ "${q_tot:-0}" -gt 0 ] && pct=$((q_blk * 100 / q_tot))

    top_blk="$(awk '/ config .* is NXDOMAIN$/{c[$6]++} END{for(d in c) printf "%d\t%s\n", c[d], d}' /tmp/dnsmasq.log 2>/dev/null | sort -rn | head -n 10 | awk 'BEGIN{printf "["} {if(NR>1)printf ","; gsub(/\\/,"\\\\",$2); gsub(/"/,"\\\"",$2); gsub(/\t/," ",$2); printf "{\"d\":\"%s\",\"n\":%d}", $2, $1} END{printf "]"}')"
    [ -z "$top_blk" ] && top_blk="[]"

    recent_q="$(tail -n 15 /tmp/dnsmasq.log 2>/dev/null | awk '/ (query\[|config .* is NXDOMAIN)/{
        if (n>0) printf ",";
        gsub(/\\/,"\\\\",$0); gsub(/"/,"\\\"",$0); gsub(/\t/," ",$0); gsub(/\r/,"",$0);
        printf "\"%s\"", $0; n++
    } BEGIN{printf "["} END{printf "]"}')"
    [ -z "$recent_q" ] && recent_q="[]"

    wl="$(json_lines_arr /etc/jmr-adblock.whitelist)"
    bl_urls="$(json_lines_arr /etc/jmr-adblock.urls)"
    upd=0; pgrep -f '/usr/sbin/jmr-adblock-update' >/dev/null 2>&1 && upd=1
    upd_log="$(tail -n 1 /var/log/jmr-adblock.log 2>/dev/null || true)"
    custom="$(cat /etc/dnsmasq.custom.conf 2>/dev/null || true)"

    # WoL saved + discovered neighbors
    wol_list="$(grep -vE '^(#|$)' /etc/jmr-wol.conf 2>/dev/null | awk -F'|' 'BEGIN{printf "["} NF>=2{
        if(n>0) printf ","; n++;
        gsub(/\\/,"\\\\",$1); gsub(/"/,"\\\"",$1); gsub(/\t/," ",$1);
        printf "{\"name\":\"%s\",\"mac\":\"%s\",\"iface\":\"%s\"}", $1, $2, ($3!=""?$3:"wlan0")
    } END{printf "]"}')"
    [ -z "$wol_list" ] && wol_list="[]"
    neigh="$(ip neigh show 2>/dev/null | awk '$5 ~ /^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$/ {
        if(n>0) printf ","; n++;
        printf "{\"ip\":\"%s\",\"dev\":\"%s\",\"mac\":\"%s\",\"state\":\"%s\"}", $1, $3, $5, $6
    } BEGIN{printf "["} END{printf "]"}')"
    [ -z "$neigh" ] && neigh="[]"

    emit_json "$(printf '{"ok":true,"dns":{"run":%d,"adblock":%s,"lan":%s,"log":%s,"rules":%d,"tot":%d,"blk":%d,"pct":%d,"upd":%d,"upd_log":"%s","top":%s,"recent":%s,"whitelist":%s,"bl_urls":%s,"custom":"%s"},"wol":{"saved":%s,"neigh":%s}}' \
        "$dm_run" "${ADBLOCK_EN:-1}" "${DNS_LAN:-1}" "${DNS_LOG:-0}" "$rules" "${q_tot:-0}" "${q_blk:-0}" "$pct" "$upd" "$(jstr "$upd_log")" \
        "$top_blk" "$recent_q" "$wl" "$bl_urls" "$(jstr "$custom")" \
        "$wol_list" "$neigh")"
}

cmd_dns_save() {
    adb="$(get_param adblock)"; lan="$(get_param lan)"; dlog="$(get_param log)"
    [ "$adb" = "1" ] || adb="0"
    [ "$lan" = "1" ] || lan="0"
    [ "$dlog" = "1" ] || dlog="0"
    printf "ADBLOCK_EN='%s'\nDNS_LAN='%s'\nDNS_LOG='%s'\n" "$adb" "$lan" "$dlog" > /etc/conf.d/jmr-pihole || json_err "Failed to save DNS settings"
    /sbin/jmr-wifi dns-reload >/dev/null 2>&1 || json_err "dnsmasq reload failed"
    json_ok "Pi-hole-lite DNS settings applied."
}

valid_http_url() {
    [ "${#1}" -le 512 ] && printf '%s' "$1" | grep -Eq '^https?://[]A-Za-z0-9._~:/?#[@!$&()*+,;=%-]+$'
}

cmd_dns_export() {
    if [ -s /etc/dnsmasq.adblock.conf ]; then
        sz="$(wc -c < /etc/dnsmasq.adblock.conf)"
        printf 'Content-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nContent-Length: %s\r\n\r\n' "$sz"
        cat /etc/dnsmasq.adblock.conf
    else
        printf 'Content-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nContent-Length: 0\r\n\r\n'
    fi
    exit 0
}

cmd_dns_fetch() {
    url="$(get_param url)"
    valid_http_url "$url" || json_err "Invalid http(s) URL"
    printf 'Content-Type: application/octet-stream\r\nCache-Control: no-store\r\n\r\n'
    exec wget -q -T 60 -U "JMR540-Adblock/1.0" -O - "$url"
}

cmd_dns_deploy() {
    [ "${REQUEST_METHOD:-GET}" = "POST" ] || json_err "POST required"
    CL="${CONTENT_LENGTH:-0}"
    case "$CL" in ''|*[!0-9]*) CL=0 ;; esac
    [ "$CL" -gt 0 ] && [ "$CL" -le 33554432 ] || json_err "Invalid upload size ($CL)"
    [ -d /data ] && TMPD="/data/.jmr-deploy.$$" || TMPD="/tmp/.jmr-deploy.$$"
    mkdir -p "$TMPD"
    trap 'rm -rf "$TMPD"' EXIT
    head -c "$CL" > "$TMPD/raw" || json_err "Failed reading upload body"
    [ -s "$TMPD/raw" ] || json_err "Empty blocklist upload"
    if head -c 2 "$TMPD/raw" 2>/dev/null | od -An -tx1 | grep -q "1f *8b"; then
        gzip -dc "$TMPD/raw" > "$TMPD/in.conf" 2>/dev/null || json_err "Corrupt gzip stream"
        rm -f "$TMPD/raw"
    else
        mv "$TMPD/raw" "$TMPD/in.conf"
    fi
    [ -s "$TMPD/in.conf" ] || json_err "Blocklist is empty"
    bad="$(grep -Ev '^local=/' "$TMPD/in.conf" | head -n 1 || true)"
    [ -z "$bad" ] || json_err "Invalid rule format: $bad"
    dnsmasq --test -C "$TMPD/in.conf" >/dev/null 2>&1 || json_err "dnsmasq syntax check failed"
    mv "$TMPD/in.conf" /etc/dnsmasq.adblock.conf
    chmod 644 /etc/dnsmasq.adblock.conf
    add_url="$(get_param add_url)"
    if [ -n "$add_url" ]; then
        valid_http_url "$add_url" || json_err "Invalid add_url"
        touch /etc/jmr-adblock.urls
        grep -Fqx "$add_url" /etc/jmr-adblock.urls 2>/dev/null || printf '%s\n' "$add_url" >> /etc/jmr-adblock.urls
    fi
    del_url="$(get_param del_url)"
    if [ -n "$del_url" ] && [ -f /etc/jmr-adblock.urls ]; then
        grep -Fvx "$del_url" /etc/jmr-adblock.urls > "$TMPD/urls.tmp" 2>/dev/null || true
        mv "$TMPD/urls.tmp" /etc/jmr-adblock.urls
    fi
    sync
    cnt="$(wc -l < /etc/dnsmasq.adblock.conf)"
    echo "Deployed from browser ($cnt unique domain rules)" > /var/log/jmr-adblock.log
    rm -rf "$TMPD"
    ( /sbin/jmr-wifi dns-reload >/dev/null 2>&1 ) </dev/null >/dev/null 2>&1 &
    emit_json "$(printf '{"ok":true,"rules":%d,"msg":"Deployed %d unique domain rules (reloading dnsmasq)..."}' "$cnt" "$cnt")"
}

cmd_dns_rule() {
    act="$(get_param act)"
    case "$act" in
        wl_add)
            dom="$(get_param domain)"
            printf '%s' "$dom" | grep -Eq '^[A-Za-z0-9._-]{3,128}$' || json_err "Invalid domain"
            grep -qx "$dom" /etc/jmr-adblock.whitelist 2>/dev/null || echo "$dom" >> /etc/jmr-adblock.whitelist
            if [ -s /etc/dnsmasq.adblock.conf ]; then
                grep -vx "local=/$dom/" /etc/dnsmasq.adblock.conf > /tmp/ad.wl.tmp && mv /tmp/ad.wl.tmp /etc/dnsmasq.adblock.conf
                /sbin/jmr-wifi dns-reload >/dev/null 2>&1 || true
            fi
            json_ok "Whitelisted $dom and reloaded dnsmasq."
            ;;
        wl_del)
            dom="$(get_param domain)"
            printf '%s' "$dom" | grep -Eq '^[A-Za-z0-9._-]{3,128}$' || json_err "Invalid domain"
            if [ -f /etc/jmr-adblock.whitelist ]; then
                grep -vx "$dom" /etc/jmr-adblock.whitelist > /tmp/wl.tmp 2>/dev/null || true
                mv /tmp/wl.tmp /etc/jmr-adblock.whitelist
            fi
            json_ok "Removed $dom from whitelist."
            ;;
        bl_url_add)
            url="$(get_param url)"
            valid_http_url "$url" || json_err "Invalid http(s) URL"
            pgrep -f '/usr/sbin/jmr-adblock-update' >/dev/null 2>&1 && json_err "Blocklist update/merge already running"
            touch /etc/jmr-adblock.urls
            grep -Fqx "$url" /etc/jmr-adblock.urls 2>/dev/null || printf '%s\n' "$url" >> /etc/jmr-adblock.urls
            ( /usr/sbin/jmr-adblock-update --merge-url "$url" >/var/log/jmr-adblock.log 2>&1 ) </dev/null >/dev/null 2>&1 &
            json_ok "Saved link and auto-merging into blocklist..."
            ;;
        bl_url_del)
            url="$(get_param url)"
            [ -n "$url" ] || json_err "Missing URL"
            pgrep -f '/usr/sbin/jmr-adblock-update' >/dev/null 2>&1 && json_err "Blocklist update/merge already running"
            if [ -f /etc/jmr-adblock.urls ]; then
                grep -Fvx "$url" /etc/jmr-adblock.urls > /tmp/blurls.tmp 2>/dev/null || true
                mv /tmp/blurls.tmp /etc/jmr-adblock.urls
            fi
            ( /usr/sbin/jmr-adblock-update >/var/log/jmr-adblock.log 2>&1 ) </dev/null >/dev/null 2>&1 &
            json_ok "Removed link and rebuilding blocklist..."
            ;;
        custom_save)
            body="$(get_param_ml rules)"
            printf '%s\n' "$body" > /tmp/dm.cust.tmp
            dnsmasq --test -C /tmp/dm.cust.tmp >/dev/null 2>&1 || { rm -f /tmp/dm.cust.tmp; json_err "Invalid dnsmasq rule syntax"; }
            mv /tmp/dm.cust.tmp /etc/dnsmasq.custom.conf
            /sbin/jmr-wifi dns-reload >/dev/null 2>&1 || json_err "Reload failed"
            json_ok "Custom DNS rules saved & applied."
            ;;
        update_lists)
            pgrep -f '/usr/sbin/jmr-adblock-update' >/dev/null 2>&1 && json_err "Blocklist update/merge already running"
            ( /usr/sbin/jmr-adblock-update >/var/log/jmr-adblock.log 2>&1 ) </dev/null >/dev/null 2>&1 &
            json_ok "Adblock list update started in background."
            ;;
        clear_log)
            : > /tmp/dnsmasq.log
            [ -f /var/run/dnsmasq.pid ] && kill -USR2 "$(cat /var/run/dnsmasq.pid 2>/dev/null)" 2>/dev/null || true
            json_ok "DNS query log cleared."
            ;;
        *) json_err "Unknown DNS action" ;;
    esac
}

cmd_wol_act() {
    act="$(get_param act)"
    mac="$(get_param mac)"
    iface="$(get_param iface)"
    name="$(get_param name)"
    case "$iface" in wlan0|ap0|usb0|'') ;; *) json_err "Invalid interface" ;; esac
    case "$act" in
        wake)
            valid_mac "$mac" || json_err "Invalid MAC address"
            out="$(ether-wake -b -i "${iface:-wlan0}" "$mac" 2>&1)" || json_err "ether-wake failed: $out"
            json_ok "Sent WoL magic packet to $mac on ${iface:-wlan0}."
            ;;
        add)
            valid_mac "$mac" || json_err "Invalid MAC address"
            [ -z "$name" ] && name="$mac"
            clean_n="$(printf '%s' "$name" | tr -cd 'A-Za-z0-9._ -')"
            printf '%s|%s|%s\n' "$clean_n" "$mac" "${iface:-wlan0}" >> /etc/jmr-wol.conf
            json_ok "Saved WoL host '$clean_n'."
            ;;
        del)
            valid_mac "$mac" || json_err "Invalid MAC address"
            grep -vi "|$mac|" /etc/jmr-wol.conf > /tmp/wol.tmp 2>/dev/null && mv /tmp/wol.tmp /etc/jmr-wol.conf
            json_ok "Removed $mac."
            ;;
        *) json_err "Unknown WoL action" ;;
    esac
}

cmd_sys_reboot() {
    [ "${REQUEST_METHOD:-GET}" = "POST" ] || json_err "POST required"
    ( sleep 1; sync; /sbin/reboot ) </dev/null >/dev/null 2>&1 &
    json_ok "Rebooting JMR540..."
}

OP="$(get_param op)"
case "$OP" in
    status)      cmd_status ;;
    wifi_scan)   cmd_wifi_scan ;;
    wifi_save)   cmd_wifi_save ;;
    wifi_act)    cmd_wifi_act ;;
    lte_save)    cmd_lte_save ;;
    lte_act)     cmd_lte_act ;;
    bt_ctrl)     cmd_bt_ctrl ;;
    bt_scan)     cmd_bt_scan ;;
    bt_dev)      cmd_bt_dev ;;
    audio_act)   cmd_audio_act ;;
    led_save)    cmd_led_save ;;
    home_status) cmd_home_status ;;
    dns_save)    cmd_dns_save ;;
    dns_rule)    cmd_dns_rule ;;
    dns_export)  cmd_dns_export ;;
    dns_fetch)   cmd_dns_fetch ;;
    dns_deploy)  cmd_dns_deploy ;;
    wol_act)     cmd_wol_act ;;
    sys_reboot)  cmd_sys_reboot ;;
    *) json_err "Unknown operation '$OP'" ;;
esac
