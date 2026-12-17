#!/vendor/bin/sh
#
# SPDX-FileCopyrightText: 2026 The LineageOS Project
# SPDX-License-Identifier: Apache-2.0
#
# User-defined throttling curve, used instead of mi_thermald.
# The board temperature is the virtual sensor of the stock mi_thermald config (this formula matches the live
# thermal_message/board_sensor_temp of the Pad within 0.3 degC; zones: battery quiet_therm charger_therm0 wifi_therm cpu_therm).
# Curves: persist.sys.ax.thermal_curve.{cpu,gpu} = "temp:percent,..." (degC, %),
# sorted by temperature. Usage: ax_thermal_curve.sh [restore]

DEFAULT_CURVE="40:100,45:100,50:90,55:75,60:55"
INTERVAL=2
MIN_PERCENT=10
GPU=/sys/class/kgsl/kgsl-3d0

read_file() {
    REPLY=
    [ -r "$1" ] && read -r REPLY < "$1"
}

zone() {
    for z in /sys/class/thermal/thermal_zone*; do
        read_file $z/type
        if [ "$REPLY" = "$1" ]; then
            REPLY=$z/temp
            return
        fi
    done
    REPLY=
}

read_temp() {
    read_file "$1"
    REPLY=${REPLY:-0}
}

zone battery; BATT=$REPLY
zone quiet_therm; QUIET=$REPLY
zone charger_therm0; CHG=$REPLY
zone wifi_therm; WIFI=$REPLY
zone cpu_therm; CPU=$REPLY

board_temp() {
    if [ -z "$BATT" ] || [ -z "$QUIET" ] || [ -z "$CHG" ] || [ -z "$WIFI" ]; then
        read_temp $CPU
        return
    fi
    read_temp $BATT; t_batt=$REPLY
    read_temp $QUIET; t_quiet=$REPLY
    read_temp $CHG; t_chg=$REPLY
    read_temp $WIFI; t_wifi=$REPLY
    read_temp $CPU; t_cpu=$REPLY
    REPLY=$(( (407 * t_batt + 101 * t_quiet + 90 * t_chg - 44 * t_wifi + 383 * t_cpu) / 1000 + 1312 ))
}

curve_percent() {
    t=$2
    prev_t=
    prev_p=100
    old_ifs=$IFS
    IFS=,
    set -- $1
    IFS=$old_ifs
    for point in "$@"; do
        pt=$(( ${point%%:*} * 1000 ))
        pp=${point##*:}
        if [ $t -le $pt ]; then
            if [ -z "$prev_t" ]; then
                prev_p=$pp
            else
                prev_p=$(( prev_p + (pp - prev_p) * (t - prev_t) / (pt - prev_t) ))
            fi
            break
        fi
        prev_t=$pt
        prev_p=$pp
    done
    [ $prev_p -lt $MIN_PERCENT ] && prev_p=$MIN_PERCENT
    [ $prev_p -gt 100 ] && prev_p=100
    REPLY=$prev_p
}

apply_cpu() {
    for p in /sys/devices/system/cpu/cpufreq/policy*; do
        read_file $p/cpuinfo_max_freq
        target=$(( REPLY * $1 / 100 ))
        read_file $p/cpuinfo_min_freq
        best=$REPLY
        read_file $p/scaling_available_frequencies
        for f in $REPLY; do
            [ $f -le $target ] && [ $f -gt $best ] && best=$f
        done
        read_file $p/scaling_max_freq
        [ "$REPLY" != "$best" ] && echo $best > $p/scaling_max_freq
    done
}

apply_gpu() {
    max=0
    min=
    read_file $GPU/gpu_available_frequencies
    freqs=$REPLY
    for f in $freqs; do
        [ $f -gt $max ] && max=$f
        { [ -z "$min" ] || [ $f -lt $min ]; } && min=$f
    done
    [ $max -eq 0 ] && return
    target=$(( max / 100 * $1 ))
    best=$min
    for f in $freqs; do
        [ $f -le $target ] && [ $f -gt $best ] && best=$f
    done
    echo $best > $GPU/max_gpuclk
}

reset_cooling() {
    for d in /sys/class/thermal/cooling_device*; do
        read_file $d/type
        case "$REPLY" in
            cpu-cluster*|gpu|cdsp|battery) echo 0 > $d/cur_state ;;
        esac
    done
}

if [ "$1" = "restore" ]; then
    apply_cpu 100
    apply_gpu 100
    exit 0
fi

reset_cooling
last_cpu=
last_gpu=
count=0
while true; do
    if [ $(( count % 5 )) -eq 0 ]; then
        cpu_curve=$(getprop persist.sys.ax.thermal_curve.cpu)
        gpu_curve=$(getprop persist.sys.ax.thermal_curve.gpu)
    fi
    board_temp
    t=$REPLY
    curve_percent "${cpu_curve:-$DEFAULT_CURVE}" $t
    cpu_p=$REPLY
    curve_percent "${gpu_curve:-$DEFAULT_CURVE}" $t
    gpu_p=$REPLY
    count=$(( (count + 1) % 15 ))
    if [ "$cpu_p" != "$last_cpu" ] || [ $count -eq 0 ]; then
        apply_cpu $cpu_p
        last_cpu=$cpu_p
    fi
    if [ "$gpu_p" != "$last_gpu" ] || [ $count -eq 0 ]; then
        apply_gpu $gpu_p
        last_gpu=$gpu_p
    fi
    sleep $INTERVAL
done
