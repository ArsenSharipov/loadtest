#!/usr/bin/env bash
#
# loadtest.sh — нагрузочное тестирование ВМ киберполигона + сбор метрик.
#
# Что делает:
#   Прогоняет фазы нагрузки по очереди (baseline -> CPU-рамп -> RAM -> диск -> сеть),
#   параллельно раз в --interval секунд снимает метрики прямо из /proc
#   (CPU/steal/iowait, load, память, swap-активность, PSI cpu/mem/io, диск %util/await/IOPS,
#   conntrack) и пишет их в CSV с колонкой "phase". В конце печатает сводку по фазам
#   (avg/max) с пометками SATURATED по порогам метода USE/PSI.
#
# Зависимости: stress-ng, fio, iperf3 (только для сетевой фазы), coreutils, awk.
#   sudo apt install -y stress-ng fio iperf3
#
# Примеры:
#   ./loadtest.sh                                  # CPU+RAM+диск, авто-параметры
#   ./loadtest.sh --duration 60 --interval 1       # дольше фазы, сэмпл раз в 1с
#   ./loadtest.sh --no-disk                         # не трогать общий HDD
#   ./loadtest.sh --iperf-server 10.0.0.50          # включить сетевую фазу
#   ./loadtest.sh --mem 8G --disk vda --yes         # явные параметры, без подтверждения
#
# ВНИМАНИЕ: дисковая фаза на общем HDD деградирует I/O ВСЕХ соседних ВМ.
#           Запускайте её, когда полигон не используется, или ставьте --no-disk.

set -euo pipefail

# ---------- параметры по умолчанию ----------
DURATION=30          # секунд на одну фазу/шаг
INTERVAL=1           # период сэмплирования метрик, сек
MEM=""               # объём для RAM-теста (по умолчанию ~50% MemAvailable)
DISK=""              # блочное устройство для метрик (по умолчанию авто)
DISK_PATH="."        # где fio создаёт тестовый файл
FIO_SIZE="2G"        # размер тестового файла fio
IPERF_SERVER=""      # адрес iperf3-сервера; пусто = пропустить сетевую фазу
DO_DISK=1
OUTDIR="loadtest_$(date +%Y%m%d_%H%M%S)"
ASSUME_YES=0

# ---------- разбор аргументов ----------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --duration)      DURATION="$2"; shift 2;;
    --interval)      INTERVAL="$2"; shift 2;;
    --mem)           MEM="$2"; shift 2;;
    --disk)          DISK="$2"; shift 2;;
    --disk-path)     DISK_PATH="$2"; shift 2;;
    --fio-size)      FIO_SIZE="$2"; shift 2;;
    --iperf-server)  IPERF_SERVER="$2"; shift 2;;
    --no-disk)       DO_DISK=0; shift;;
    --outdir)        OUTDIR="$2"; shift 2;;
    --yes|-y)        ASSUME_YES=1; shift;;
    -h|--help)       grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0;;
    *) echo "Неизвестный аргумент: $1"; exit 1;;
  esac
done

# ---------- проверка зависимостей ----------
need() { command -v "$1" >/dev/null 2>&1 || { echo "Нет утилиты '$1' (sudo apt install -y $2)"; MISS=1; }; }
MISS=0
need awk awk
need stress-ng stress-ng
[[ $DO_DISK -eq 1 ]] && need fio fio
[[ -n "$IPERF_SERVER" ]] && need iperf3 iperf3
[[ $MISS -eq 1 ]] && exit 1

# ---------- авто-определение диска и памяти ----------
if [[ -z "$DISK" ]]; then
  SRC="$(findmnt -no SOURCE / 2>/dev/null || echo /dev/sda)"
  DISK="$(lsblk -no PKNAME "$SRC" 2>/dev/null | head -1)"
  [[ -z "$DISK" ]] && DISK="$(basename "$SRC" | sed 's/[0-9]*$//')"
fi
NCPU="$(nproc)"
if [[ -z "$MEM" ]]; then
  AVAIL_KB="$(awk '/MemAvailable/{print $2}' /proc/meminfo)"
  MEM="$(( AVAIL_KB / 2 ))K"      # консервативно: половина доступной памяти
fi

echo "=== Параметры теста ==="
echo "  Длительность фазы : ${DURATION}s | сэмпл: ${INTERVAL}s | CPU ядер: ${NCPU}"
echo "  Диск (метрики)    : ${DISK} | дисковая фаза: $([[ $DO_DISK -eq 1 ]] && echo да || echo нет)"
echo "  RAM-нагрузка      : ${MEM}"
echo "  Сетевая фаза      : $([[ -n "$IPERF_SERVER" ]] && echo "iperf3 -> $IPERF_SERVER" || echo пропуск)"
echo "  Каталог вывода    : ${OUTDIR}"
echo
if [[ $DO_DISK -eq 1 ]]; then
  echo "ВНИМАНИЕ: дисковая фаза нагрузит общий HDD и затронет соседние ВМ."
fi
if [[ $ASSUME_YES -eq 0 ]]; then
  read -r -p "Продолжить? [y/N] " ans
  [[ "$ans" =~ ^[Yy]$ ]] || { echo "Отменено."; exit 0; }
fi

mkdir -p "$OUTDIR"
CSV="$OUTDIR/metrics.csv"
PHASEFILE="$OUTDIR/.phase"
SUMMARY="$OUTDIR/summary.txt"
echo "baseline" > "$PHASEFILE"

# ---------- сборщик метрик (awk, читает /proc, пишет CSV) ----------
SAMPLER_AWK="$OUTDIR/sampler.awk"
cat > "$SAMPLER_AWK" <<'AWK'
function getval(file, key,    l, a, v) {       # вернуть число по ключу из файла вида "Key: val"
  v = -1
  while ((getline l < file) > 0) { split(l, a, " "); if (a[1] == key) { v = a[2]; break } }
  close(file); return v
}
function psi(file,    l, a, b) {               # вернуть some avg10 (или -1)
  v = -1
  while ((getline l < file) > 0) { if (l ~ /^some/) { split(l, a, " "); split(a[2], b, "="); v = b[2]; break } }
  close(file); return v
}
function readstat(    l, a, n, i) {            # /proc/stat: total/idle/iowait/steal -> globals
  while ((getline l < "/proc/stat") > 0) {
    if (l ~ /^cpu /) { n = split(l, a, " ")
      g_user=a[2]; g_idle=a[5]; g_iowait=a[6]; g_steal=a[9]
      g_total=0; for (i=2;i<=n;i++) g_total+=a[i]; break }
  } close("/proc/stat")
}
function readdisk(dev,    l, a) {              # /proc/diskstats -> globals для dev
  d_reads=d_writes=d_rms=d_wms=d_ticks=0
  while ((getline l < "/proc/diskstats") > 0) {
    split(l, a, " ")
    if (a[3] == dev) { d_reads=a[4]; d_rms=a[7]; d_writes=a[8]; d_wms=a[11]; d_ticks=a[13]; break }
  } close("/proc/diskstats")
}
function vmstat(key,    l, a, v) { v=0
  while ((getline l < "/proc/vmstat") > 0) { split(l,a," "); if (a[1]==key){v=a[2];break} }
  close("/proc/vmstat"); return v
}
function loadone(    l, a) { getline l < "/proc/loadavg"; close("/proc/loadavg"); split(l,a," "); return a[1] }
BEGIN {
  print "timestamp,phase,cpu_busy,cpu_steal,cpu_iowait,load1,mem_avail_pct,swap_free_pct,swap_in_pg,swap_out_pg,psi_cpu,psi_mem,psi_io,disk_util,disk_await_ms,disk_iops,conntrack"
  fflush()
  readstat(); pt=g_total; pi=g_idle; pw=g_iowait; ps=g_steal
  readdisk(DEV); pr=d_reads; pwr=d_writes; prms=d_rms; pwms=d_wms; ptk=d_ticks
  pin=vmstat("pswpin"); pout=vmstat("pswpout")
  while (1) {
    system("sleep " IVAL)
    readstat()
    dt=g_total-pt; di=g_idle-pi; dw=g_iowait-pw; ds=g_steal-ps
    cpu = dt>0 ? (dt-di-dw)/dt*100 : 0
    iow = dt>0 ? dw/dt*100 : 0
    stl = dt>0 ? ds/dt*100 : 0
    pt=g_total; pi=g_idle; pw=g_iowait; ps=g_steal
    readdisk(DEV)
    dios=(d_reads+d_writes)-(pr+pwr); dms=(d_rms+d_wms)-(prms+pwms); dtk=d_ticks-ptk
    util=dtk/(IVAL*1000)*100; if (util>100) util=100
    awt = dios>0 ? dms/dios : 0
    iops = dios/IVAL
    pr=d_reads; pwr=d_writes; prms=d_rms; pwms=d_wms; ptk=d_ticks
    cin=vmstat("pswpin"); cout=vmstat("pswpout"); din=cin-pin; dout=cout-pout; pin=cin; pout=cout
    memt=getval("/proc/meminfo","MemTotal:"); mema=getval("/proc/meminfo","MemAvailable:")
    swt=getval("/proc/meminfo","SwapTotal:"); swf=getval("/proc/meminfo","SwapFree:")
    memp = memt>0 ? mema/memt*100 : -1
    swp  = swt>0  ? swf/swt*100   : 100
    pc=psi("/proc/pressure/cpu"); pm=psi("/proc/pressure/memory"); pio=psi("/proc/pressure/io")
    ct=-1; if ((getline l < "/proc/sys/net/netfilter/nf_conntrack_count")>0) ct=l
    close("/proc/sys/net/netfilter/nf_conntrack_count")
    ph="baseline"; if ((getline l < PHASEF)>0) ph=l; close(PHASEF)
    ts=strftime("%H:%M:%S")
    printf "%s,%s,%.1f,%.2f,%.1f,%s,%.1f,%.1f,%d,%d,%s,%s,%s,%.1f,%.2f,%.0f,%s\n",
           ts,ph,cpu,stl,iow,loadone(),memp,swp,din,dout,pc,pm,pio,util,awt,iops,ct
    fflush()
    printf "[%s] %-10s cpu=%5.1f%% steal=%4.1f%% iow=%4.1f%% mem_av=%4.1f%% swpout=%d disk_util=%5.1f%% await=%6.2fms iops=%.0f\n",
           ts,ph,cpu,stl,iow,memp,dout,util,awt,iops > "/dev/stderr"
  }
}
AWK

# запускаем сборщик в фоне
awk -v DEV="$DISK" -v IVAL="$INTERVAL" -v PHASEF="$PHASEFILE" -f "$SAMPLER_AWK" >> "$CSV" &
SAMPLER_PID=$!
cleanup() { kill "$SAMPLER_PID" 2>/dev/null || true; rm -f "$DISK_PATH/.fio_loadtest" 2>/dev/null || true; }
trap cleanup EXIT

phase() { echo "$1" > "$PHASEFILE"; echo; echo ">>> ФАЗА: $1"; }
settle() { phase "cooldown"; sleep 5; }

# ---------- ФАЗЫ НАГРУЗКИ ----------
phase "baseline"; sleep "$DURATION"; settle

# CPU-рамп: ступенчато наращиваем число воркеров -> ищем, где появляется steal/PSI
STEPS=(1 2 4 8 16)
for w in "${STEPS[@]}"; do
  [[ "$w" -gt "$NCPU" ]] && break
  phase "cpu_${w}w"
  stress-ng --cpu "$w" --cpu-method matrixprod --timeout "${DURATION}s" >/dev/null 2>&1 || true
done
# финальный шаг = все ядра
phase "cpu_${NCPU}w"
stress-ng --cpu "$NCPU" --cpu-method matrixprod --timeout "${DURATION}s" >/dev/null 2>&1 || true
settle

# RAM
phase "memory_${MEM}"
stress-ng --vm 4 --vm-bytes "$MEM" --vm-keep --timeout "${DURATION}s" >/dev/null 2>&1 || true
settle

# Диск (fio mixed random) — опционально
if [[ $DO_DISK -eq 1 ]]; then
  phase "disk_randrw"
  fio --name=loadtest --filename="$DISK_PATH/.fio_loadtest" --size="$FIO_SIZE" \
      --rw=randrw --rwmixread=70 --bs=4k --iodepth=16 --direct=1 \
      --runtime="$DURATION" --time_based --group_reporting >/dev/null 2>&1 || true
  rm -f "$DISK_PATH/.fio_loadtest"
  settle
fi

# Сеть — опционально
if [[ -n "$IPERF_SERVER" ]]; then
  phase "network_iperf3"
  iperf3 -c "$IPERF_SERVER" -t "$DURATION" >/dev/null 2>&1 || echo "  iperf3 к $IPERF_SERVER не удался (сервер запущен с -s?)"
  settle
fi

phase "done"; sleep 2
kill "$SAMPLER_PID" 2>/dev/null || true; trap - EXIT
rm -f "$DISK_PATH/.fio_loadtest" 2>/dev/null || true

# ---------- АНАЛИЗ: сводка по фазам с пометками насыщения ----------
echo; echo "=== СВОДКА (avg / max по фазам) ===" | tee "$SUMMARY"
awk -F',' 'NR==1{next}
{
  p=$2; n[p]++
  for (c=3;c<=16;c++){ v=$c+0; s[p,c]+=v; if (v>mx[p,c]) mx[p,c]=v }
  order[p]=order[p]?order[p]:++idx
}
END{
  # восстановить порядок появления фаз
  for (p in order) ord[order[p]]=p
  printf "%-14s %7s %7s %7s %8s %8s %8s %9s %8s\n",
         "phase","cpu%","steal%","iow%","mem_av%","psi_io","util%","await_ms","iops"
  for (i=1;i<=idx;i++){ p=ord[i]; if (p=="") continue
    printf "%-14s %7.1f %7.1f %7.1f %8.1f %8s %8.1f %9.2f %8.0f\n",
      p, s[p,3]/n[p], mx[p,4], mx[p,5], s[p,7]/n[p], (mx[p,13]<0?"n/a":sprintf("%.1f",mx[p,13])),
      mx[p,14], mx[p,15], mx[p,16]
    # флаги насыщения (по max)
    f=""
    if (mx[p,4]>10)  f=f" STEAL>10"
    if (mx[p,13]+0>20) f=f" PSI_IO>20"
    if (mx[p,5]>20)  f=f" IOWAIT>20"
    if (mx[p,14]>90) f=f" DISK_UTIL>90"
    if (mx[p,15]>50) f=f" AWAIT>50ms"
    if (mx[p,10]>0)  f=f" SWAP_OUT"
    if (s[p,7]/n[p]<10) f=f" MEM_LOW"
    if (f!="") printf "   -> SATURATED:%s\n", f
  }
}' "$CSV" | tee -a "$SUMMARY"

echo; echo "Данные:    $CSV"
echo "Сводка:    $SUMMARY"
echo "График:    напр.  gnuplot / импорт CSV в Excel; колонка phase = метка сценария."