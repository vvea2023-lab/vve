#!/usr/bin/env bash
# WiFi 与网络环境诊断脚本（macOS / Linux）
# - 只读：不修改任何系统设置，不需要 sudo
# - 不上传数据：报告只保存在本机（测速会从公共 CDN 下载数据，但不发送个人信息）
# - 报告中的 MAC / BSSID 自动打码
# 用法：bash wifi_diag.sh          （加 --quick 跳过测速）

QUICK=0
[ "${1:-}" = "--quick" ] && QUICK=1
export LC_ALL=C
OS=$(uname -s)
TMPD=$(mktemp -d 2>/dev/null || mktemp -d -t wifidiag)
trap 'rm -rf "$TMPD"' EXIT
REPORT="$TMPD/report.txt"
ADVICE="$TMPD/advice.txt"
: > "$REPORT"; : > "$ADVICE"

mask() { sed -E 's/([0-9A-Fa-f]{2}):([0-9A-Fa-f]{2}):([0-9A-Fa-f]{2}):[0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}/\1:\2:\3:xx:xx:xx/g'; }
out() { printf '%s\n' "$*" | mask | tee -a "$REPORT"; }
section() { out ""; out "================================================================"; out "  $*"; out "================================================================"; }
progress() { printf '  ... %s\n' "$*" >&2; }
# 优先级 1=高 2=中 3=可选
advice() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$ADVICE"; }
have() { command -v "$1" >/dev/null 2>&1; }
num_lt() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a!="" && a+0<b+0)}'; }
num_ge() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a!="" && a+0>=b+0)}'; }

# ---------- ping：输出 "loss avg min max jitter" ----------
ping_stats() {  # $1=target $2=count
  local t="$1" c="${2:-10}" o
  if [ "$OS" = "Darwin" ]; then
    o=$(ping -c "$c" -i 0.2 -t $((c + 5)) "$t" 2>/dev/null)
    printf '%s' "$o" | grep -q 'packet loss' || o=$(ping -c "$c" -t $((c * 2 + 5)) "$t" 2>/dev/null)
  else
    o=$(ping -c "$c" -i 0.2 -w $((c + 5)) "$t" 2>/dev/null)
    printf '%s' "$o" | grep -q 'packet loss' || o=$(ping -c "$c" -w $((c * 2 + 5)) "$t" 2>/dev/null)
  fi
  local loss rtt
  loss=$(printf '%s\n' "$o" | grep -oE '[0-9.]+% packet loss' | grep -oE '^[0-9.]+')
  rtt=$(printf '%s\n' "$o" | grep -E 'min/avg/max' | sed -E 's/.*= *//; s/ *ms.*//')
  [ -z "$loss" ] && loss=100
  if [ -n "$rtt" ]; then
    printf '%s %s\n' "$loss" "$(printf '%s' "$rtt" | awk -F/ '{printf "%s %s %s %s", $2, $1, $3, $4}')"
  else
    printf '%s - - - -\n' "$loss"
  fi
}

ping6_stats() {
  local o
  if [ "$OS" = "Darwin" ]; then o=$(ping6 -c 5 "$1" 2>/dev/null); else o=$(ping -6 -c 5 -w 8 "$1" 2>/dev/null); fi
  printf '%s\n' "$o" | grep -oE '[0-9.]+% packet loss' | grep -oE '^[0-9.]+' || echo 100
}

pmtu() {  # 二分查找路径 MTU
  local t="$1" lo=1000 hi=1472 best="" mid
  probe() {
    if [ "$OS" = "Darwin" ]; then ping -D -s "$1" -c 1 -t 2 "$t" >/dev/null 2>&1
    else ping -M do -s "$1" -c 1 -W 2 "$t" >/dev/null 2>&1; fi
  }
  probe 64 || { echo ""; return; }
  while [ $lo -le $hi ]; do
    mid=$(( (lo + hi) / 2 ))
    if probe $mid; then best=$mid; lo=$((mid + 1)); else hi=$((mid - 1)); fi
  done
  [ -n "$best" ] && echo $((best + 28))
}

dns_median() {  # $1=server → "median_ms fail total"
  local s="$1" d t times="" fail=0 total=0
  for d in $DOMAINS; do dig +tries=1 +time=2 "@$s" "$d" A >/dev/null 2>&1; done   # 预热
  for _ in 1 2; do
    for d in $DOMAINS; do
      total=$((total + 1))
      t=$(dig +tries=1 +time=2 "@$s" "$d" A 2>/dev/null | awk '/Query time/{print $4}')
      if [ -n "$t" ]; then times="$times $t"; else fail=$((fail + 1)); fi
    done
  done
  local med="-"
  [ -n "$times" ] && med=$(printf '%s\n' $times | sort -n | awk '{a[NR]=$1} END{if(NR==0){print "-"} else if(NR%2){print a[(NR+1)/2]} else {print (a[NR/2]+a[NR/2+1])/2}}')
  echo "$med $fail $total"
}

download_test() {  # $1=seconds $2..=候选URL → 设置 DL_URL DL_MBPS
  local secs="$1"; shift
  DL_URL=""; DL_MBPS=""
  local u code
  for u in "$@"; do
    code=$(curl -s -o /dev/null -r 0-1023 --max-time 6 -w '%{http_code}' "$u" 2>/dev/null)
    case "$code" in 200|206) DL_URL="$u"; break ;; esac
  done
  [ -z "$DL_URL" ] && return 1
  local i
  for i in 1 2 3 4; do
    curl -s -o /dev/null --max-time "$secs" -w '%{size_download} %{time_total}\n' "$DL_URL" > "$TMPD/dl$i" 2>/dev/null &
  done
  if [ -n "${BB_TARGET:-}" ]; then sleep 1.5; LOADED=$(ping_stats "$BB_TARGET" 12); fi
  wait
  DL_MBPS=$(cat "$TMPD"/dl[1-4] 2>/dev/null | awk '{b+=$1; if($2>t)t=$2} END{if(t>0 && b>0) printf "%.1f", b*8/t/1e6}')
  rm -f "$TMPD"/dl[1-4]
}

printf '\n正在检测 WiFi 与网络环境，约需 1～2 分钟……\n\n' >&2

# ============================================================
# WiFi 信息
# ============================================================
progress "读取 WiFi 连接信息"
SSID=""; CHANNEL=""; BAND=""; RSSI=""; NOISE=""; SECURITY=""; PHY=""; RATE=""; SIGPCT=""; WIFI_IF=""
NEIGHBORS="$TMPD/neighbors"   # 每行：band channel rssi_dbm
: > "$NEIGHBORS"
if [ "$OS" = "Darwin" ]; then
  SP=$(system_profiler SPAirPortDataType 2>/dev/null)
  WIFI_IF=$(networksetup -listallhardwareports 2>/dev/null | awk '/Wi-Fi|AirPort/{getline; print $2; exit}')
  SUPPORTED=$(printf '%s\n' "$SP" | awk -F': ' '/Supported PHY Modes/{print $2; exit}')
  CUR=$(printf '%s\n' "$SP" | awk '/Current Network Information:/{f=1; next} /Other Local Wi-Fi Networks:/{f=0} f')
  SSID=$(printf '%s\n' "$CUR" | awk 'NR==1{gsub(/^ +| *:$/,""); print}')
  PHY=$(printf '%s\n' "$CUR" | awk -F': ' '/PHY Mode/{print $2; exit}')
  CH_RAW=$(printf '%s\n' "$CUR" | awk -F': ' '/Channel:/{print $2; exit}')
  CHANNEL=$(printf '%s' "$CH_RAW" | grep -oE '^[0-9]+')
  BAND=$(printf '%s' "$CH_RAW" | grep -oE '[0-9.]+GHz' | head -1)
  SECURITY=$(printf '%s\n' "$CUR" | awk -F': ' '/Security:/{print $2; exit}')
  SN=$(printf '%s\n' "$CUR" | awk -F': ' '/Signal \/ Noise/{print $2; exit}')
  RSSI=$(printf '%s' "$SN" | grep -oE '^-?[0-9]+')
  NOISE=$(printf '%s' "$SN" | awk -F'/' '{print $2}' | grep -oE -e '-?[0-9]+')
  RATE=$(printf '%s\n' "$CUR" | awk -F': ' '/Transmit Rate/{print $2; exit}')
  printf '%s\n' "$SP" | awk '
    /Other Local Wi-Fi Networks:/{f=1; next}
    f && /Channel:/ { split($0,a,": "); ch=a[2]; sub(/ .*/,"",ch); band=(a[2] ~ /2GHz/)?"2.4GHz":((a[2] ~ /6GHz/)?"6GHz":"5GHz") }
    f && /Signal \/ Noise/ { split($0,b,": "); s=b[2]; sub(/ dBm.*/,"",s); if (ch!="") print band, ch, s; ch="" }
  ' > "$NEIGHBORS"
  case "$BAND" in 2GHz) BAND="2.4GHz" ;; esac
else
  if have nmcli; then
    ACTIVE=$(nmcli -t -f IN-USE,SSID,CHAN,FREQ,RATE,SIGNAL,SECURITY dev wifi list 2>/dev/null | grep '^\*' | head -1)
    if [ -n "$ACTIVE" ]; then
      SECURITY=$(printf '%s' "$ACTIVE" | awk -F: '{print $NF}')
      SIGPCT=$(printf '%s' "$ACTIVE" | awk -F: '{print $(NF-1)}')
      RATE=$(printf '%s' "$ACTIVE" | awk -F: '{print $(NF-2)}')
      FREQ=$(printf '%s' "$ACTIVE" | awk -F: '{print $(NF-3)}' | grep -oE '[0-9]+')
      CHANNEL=$(printf '%s' "$ACTIVE" | awk -F: '{print $(NF-4)}')
      SSID=$(printf '%s' "$ACTIVE" | awk -F: '{for(i=2;i<=NF-5;i++) printf "%s%s", $i, (i<NF-5?":":"")}' | sed 's/\\:/:/g')
      if [ -z "$SECURITY" ] || [ "$SECURITY" = "--" ]; then SECURITY="None"; fi
      if [ -n "$FREQ" ]; then
        if [ "$FREQ" -lt 3000 ]; then BAND="2.4GHz"; elif [ "$FREQ" -lt 5925 ]; then BAND="5GHz"; else BAND="6GHz"; fi
      fi
    fi
    nmcli -t -f IN-USE,SSID,CHAN,FREQ,SIGNAL dev wifi list 2>/dev/null | grep -v '^\*' | awk -F: '{
      f=$(NF-1)+0; band=(f<3000)?"2.4GHz":((f<5925)?"5GHz":"6GHz");
      print band, $(NF-2), int($NF/2 - 100) }' > "$NEIGHBORS"
    WIFI_IF=$(nmcli -t -f DEVICE,TYPE,STATE dev 2>/dev/null | awk -F: '$2=="wifi" && $3=="connected"{print $1; exit}')
    CONN=$(nmcli -t -f NAME,DEVICE con show --active 2>/dev/null | awk -F: -v d="$WIFI_IF" '$2==d{print $1; exit}')
    [ -n "$CONN" ] && CLONED_MAC=$(nmcli -g 802-11-wireless.cloned-mac-address con show "$CONN" 2>/dev/null)
  fi
  if [ -n "$WIFI_IF" ] && have iw; then
    LINK=$(iw dev "$WIFI_IF" link 2>/dev/null)
    RSSI=$(printf '%s\n' "$LINK" | awk '/signal:/{print $2; exit}')
    BR=$(printf '%s\n' "$LINK" | awk -F': ' '/tx bitrate/{print $2; exit}')
    [ -n "$BR" ] && RATE="$BR"
    PHY=$(printf '%s\n' "$BR" | grep -oE 'EHT|HE|VHT|HT' | head -1)
    case "$PHY" in EHT) PHY="802.11be (WiFi 7)";; HE) PHY="802.11ax (WiFi 6)";; VHT) PHY="802.11ac (WiFi 5)";; HT) PHY="802.11n (WiFi 4)";; esac
  fi
  [ -z "$RSSI" ] && [ -n "$SIGPCT" ] && RSSI=$((SIGPCT / 2 - 100)) && RSSI_EST="（由百分比估算）"
fi

# ============================================================
# IP / DNS / 系统设置
# ============================================================
progress "读取网关 / DNS / 防火墙 / 代理 / IPv6"
if [ "$OS" = "Darwin" ]; then
  GW=$(route -n get default 2>/dev/null | awk '/gateway:/{print $2}')
  SYSDNS=$(scutil --dns 2>/dev/null | awk '/nameserver\[[0-9]+\]/{print $3}' | grep -E '^[0-9.]+$' | awk '!s[$0]++' | head -3 | tr '\n' ' ')
  FW=$(/usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate 2>/dev/null)
  STEALTH=$(/usr/libexec/ApplicationFirewall/socketfilterfw --getstealthmode 2>/dev/null)
  PROXY=$(scutil --proxy 2>/dev/null | awk '/(HTTPEnable|HTTPSEnable|SOCKSEnable|ProxyAutoConfigEnable) : 1/{print $1}' | tr '\n' ' ')
  PAC=$(scutil --proxy 2>/dev/null | awk -F' : ' '/ProxyAutoConfigURLString/{print $2}')
  V6=$(ifconfig "${WIFI_IF:-en0}" 2>/dev/null | awk '/inet6 / && $2 !~ /^fe80/ && $2 !~ /^f[cd]/ {print $2}' | head -1)
  V6TEMP=$(ifconfig "${WIFI_IF:-en0}" 2>/dev/null | grep -c 'temporary')
  MTU_LOCAL=$(ifconfig "${WIFI_IF:-en0}" 2>/dev/null | awk '/mtu/{for(i=1;i<=NF;i++) if($i=="mtu") print $(i+1); exit}')
  VPNIF=$(ifconfig 2>/dev/null | grep -oE '^(utun|ppp|tap|tun|ipsec)[0-9]+' | tr '\n' ' ')
else
  GW=$(ip route show default 2>/dev/null | awk '{print $3; exit}')
  if have resolvectl; then
    SYSDNS=$(resolvectl dns 2>/dev/null | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | awk '!s[$0]++' | head -3 | tr '\n' ' ')
  fi
  [ -z "$SYSDNS" ] && SYSDNS=$(awk '/^nameserver/{print $2}' /etc/resolv.conf 2>/dev/null | grep -E '^[0-9.]+$' | head -3 | tr '\n' ' ')
  FW=""
  if have systemctl; then
    for s in firewalld ufw nftables; do systemctl is-active --quiet "$s" 2>/dev/null && FW="$FW $s=active"; done
  fi
  PROXY=$(printf '%s\n' "${http_proxy:-}" "${https_proxy:-}" "${HTTP_PROXY:-}" "${HTTPS_PROXY:-}" "${all_proxy:-}" | awk 'NF && !s[$0]++' | tr '\n' ' ')
  V6=$(ip -6 addr show scope global 2>/dev/null | awk '/inet6/ && $2 !~ /^f[cd]/{print $2; exit}')
  V6TEMP=$(ip -6 addr show scope global 2>/dev/null | grep -c 'temporary')
  [ -n "$WIFI_IF" ] && MTU_LOCAL=$(cat "/sys/class/net/$WIFI_IF/mtu" 2>/dev/null)
  VPNIF=$(ip -o link show up 2>/dev/null | awk -F': ' '{print $2}' | grep -E '^(tun|tap|wg|ppp|tailscale|zt|utun)' | tr '\n' ' ')
fi

# ============================================================
# 延迟 / DNS / MTU / 测速
# ============================================================
progress "测试延迟 / 丢包 / 抖动"
GWP=""; [ -n "$GW" ] && GWP=$(ping_stats "$GW" 30)
P_ALI=$(ping_stats 223.5.5.5 10)
P_TX=$(ping_stats 119.29.29.29 10)
P_114=$(ping_stats 114.114.114.114 10)
P_CF=$(ping_stats 1.1.1.1 10)
P_GG=$(ping_stats 8.8.8.8 10)
V6LOSS=""; [ -n "$V6" ] && V6LOSS=$(ping6_stats 2400:3200::1)

DOMAINS="www.baidu.com www.qq.com www.taobao.com www.bilibili.com github.com"
DNSRES="$TMPD/dns"; : > "$DNSRES"
HIJACK=""
if have dig; then
  progress "测试 DNS 解析速度"
  for s in $SYSDNS; do printf '%s\t%s\n' "当前系统DNS($s)" "$(dns_median "$s")" >> "$DNSRES"; done
  for pair in "阿里AliDNS:223.5.5.5" "腾讯DNSPod:119.29.29.29" "114DNS:114.114.114.114" "Cloudflare:1.1.1.1" "Google:8.8.8.8" "Quad9:9.9.9.9"; do
    printf '%s\t%s\n' "${pair%%:*} ${pair#*:}" "$(dns_median "${pair#*:}")" >> "$DNSRES"
  done
  NX="nx$(LC_ALL=C tr -dc 'a-z0-9' </dev/urandom 2>/dev/null | head -c 14).com"
  HIJACK=$(dig +short +tries=1 +time=3 "$NX" A 2>/dev/null | grep -E '^[0-9.]+$' | tr '\n' ' ' | sed 's/ *$//')
fi

progress "测试路径 MTU"
PMTU=$(pmtu 223.5.5.5); [ -z "$PMTU" ] && PMTU=$(pmtu 114.114.114.114)

LOADED=""; DL_CN=""; DL_CN_URL=""; DL_INTL=""
if [ $QUICK -eq 0 ] && have curl; then
  progress "下载测速：国内 CDN（约 12 秒，同时测负载下延迟）"
  BB_TARGET=223.5.5.5
  set -- $P_ALI; [ "$1" = "100" ] && BB_TARGET="$GW"
  download_test 10 "https://dldir1.qq.com/weixin/Windows/WeChatSetup.exe" \
    "https://mirrors.aliyun.com/ubuntu/ls-lR.gz" "https://mirrors.tuna.tsinghua.edu.cn/ubuntu/ls-lR.gz"
  DL_CN="$DL_MBPS"; DL_CN_URL="$DL_URL"; BB_USED="$BB_TARGET"
  progress "下载测速：国际线路 Cloudflare（约 8 秒）"
  BB_TARGET=""
  download_test 8 "https://speed.cloudflare.com/__down?bytes=100000000"
  DL_INTL="$DL_MBPS"
fi

# ============================================================
# 分析
# ============================================================
if [ -z "$SSID$CHANNEL$RSSI" ]; then
  advice 3 "WiFi" "未读取到 WiFi 连接信息（可能在用网线，或系统隐藏了 WiFi 详情）。WiFi 相关检测已跳过，网络质量检测仍有效。"
else
  if num_lt "$RSSI" -72; then
    advice 1 "信号" "WiFi 信号弱（约 ${RSSI} dBm），是速度慢、卡顿、断流最常见的原因。按顺序尝试：① 路由器放房屋中央、离地 1 米以上，远离金属柜/鱼缸/微波炉；② 多房间/多楼层用 Mesh（优先网线回程）；③ 固定设备直接插网线。"
  elif num_lt "$RSSI" -65; then
    advice 2 "信号" "WiFi 信号一般（约 ${RSSI} dBm）。日常够用，视频会议/游戏偶尔会抖。可调整路由器位置、减少隔墙。"
  fi
  if [ -n "$NOISE" ] && [ -n "$RSSI" ]; then
    SNR=$((RSSI - NOISE))
    [ "$SNR" -lt 25 ] && advice 2 "信号" "信噪比只有 ${SNR} dB（<25 dB 会明显降速）。说明附近干扰较大或信号偏弱，参考信号与信道建议。"
  fi
  if [ "$BAND" = "2.4GHz" ]; then
    advice 2 "频段" "当前连接的是 2.4GHz：穿墙好，但速度上限低、干扰大。在路由器附近时建议连 5GHz；若路由器开了「双频合一」，可开「5G 优先」或拆成两个名字手动选。"
  fi
  case "$PHY" in *802.11n*|*802.11g*|*802.11b*|"802.11a") advice 2 "设备" "当前连接协议为 ${PHY}（WiFi 4 或更老）。若已连 5GHz 仍是这样，说明路由器较老，升级 WiFi 6/6E/7 路由器提升明显。" ;; esac
  case "$SECURITY" in
    *[Nn]one*|*Open*) advice 1 "安全" "当前 WiFi 没有加密！同一网络内的人能看到你的明文流量。自家网络请立即改为 WPA2-AES 或 WPA3；公共 WiFi 只访问 HTTPS 网站，不要登录银行/支付。" ;;
    *WEP*) advice 1 "安全" "当前 WiFi 使用 WEP 加密，几分钟即可破解，等同未加密。请改为 WPA2-AES 或 WPA3。" ;;
    *WPA3*) : ;;
    *WPA2*) advice 3 "安全" "当前为 WPA2 加密（合格）。若路由器和设备都支持，可升级 WPA3 或「WPA2/WPA3 混合」，并确认 WiFi 密码 ≥12 位。" ;;
    *WPA*) advice 1 "安全" "当前加密方式过时（${SECURITY}），WPA1/TKIP 有已知漏洞且限速 54Mbps。请改为 WPA2-AES 或 WPA3。" ;;
  esac
fi

# 信道拥挤度（信号 ≥ -80 dBm 的其他网络）
CHANREPORT=""
if [ -s "$NEIGHBORS" ] && [ -n "$CHANNEL" ]; then
  if [ "$BAND" = "2.4GHz" ]; then
    CHANREPORT=$(awk -v my="$CHANNEL" '
      $1=="2.4GHz" && $3>=-80 { n++; ch[n]=$2; s[n]=$3+100 }
      END {
        split("1 6 11 " my, cand, " ");
        for (k in cand) { c=cand[k]; sc[c]=0; cnt[c]=0; for (i=1;i<=n;i++) { d=ch[i]-c; if (d<0) d=-d; if (d<5) { sc[c]+=s[i]; cnt[c]++ } } }
        best=1; for (c in sc) if ((c==1||c==6||c==11) && sc[c]<sc[best]) best=c;
        printf "  信道1：%d 个  信道6：%d 个  信道11：%d 个（较强的其他网络）\n", cnt[1], cnt[6], cnt[11];
        printf "BEST %s %d %d %d\n", best, cnt[my], sc[my], sc[best];
      }' "$NEIGHBORS")
    set -- $(printf '%s\n' "$CHANREPORT" | awk '/^BEST/{print $2, $3, $4, $5}')
    CHANREPORT=$(printf '%s\n' "$CHANREPORT" | grep -v '^BEST')
    case "$CHANNEL" in
      1|6|11) if [ "$1" != "$CHANNEL" ] && [ "${2:-0}" -ge 3 ] && [ $(( ${4:-0} * 10 )) -lt $(( ${3:-0} * 6 )) ]; then
                advice 2 "信道" "你的 2.4GHz 信道 ${CHANNEL} 比较拥挤（附近 ${2} 个较强网络），建议在路由器改为信道 ${1}，频宽 20MHz。"; fi ;;
      *) advice 2 "信道" "你的 2.4GHz 在信道 ${CHANNEL}，会与相邻信道互相干扰。只建议用 1/6/11，根据扫描推荐信道 ${1}，频宽 20MHz。" ;;
    esac
  elif [ "$BAND" = "5GHz" ]; then
    CHANREPORT=$(awk -v my="$CHANNEL" '
      function blk(c){ if(c>=36&&c<=48)return "36-48"; if(c>=52&&c<=64)return "52-64(DFS)"; if(c>=100&&c<=112)return "100-112(DFS)"; if(c>=116&&c<=128)return "116-128(DFS)"; if(c>=132&&c<=144)return "132-144(DFS)"; if(c>=149&&c<=161)return "149-161"; return "165+" }
      $1=="5GHz" && $3>=-80 { b=blk($2); cnt[b]++; sc[b]+=$3+100 }
      END {
        mb=blk(my); printf "  你所在信道组 %s：%d 个较强的其他网络；36-48：%d 个；149-161：%d 个\n", mb, cnt[mb], cnt["36-48"], cnt["149-161"];
        alt=(sc["36-48"]<=sc["149-161"])?"36-48":"149-161";
        printf "BEST %s %d %d %d\n", alt, cnt[mb], sc[mb], sc[alt];
      }' "$NEIGHBORS")
    set -- $(printf '%s\n' "$CHANREPORT" | awk '/^BEST/{print $2, $3, $4, $5}')
    CHANREPORT=$(printf '%s\n' "$CHANREPORT" | grep -v '^BEST')
    MYB=$(awk -v c="$CHANNEL" 'BEGIN{ if(c>=36&&c<=48)print "36-48"; else if(c>=149&&c<=161)print "149-161"; else print "other" }')
    if [ "${2:-0}" -ge 3 ] && [ "$1" != "$MYB" ] && [ $(( ${4:-0} * 10 )) -lt $(( ${3:-0} * 6 )) ]; then
      advice 2 "信道" "你的 5GHz 信道 ${CHANNEL} 所在信道组较拥挤（附近 ${2} 个较强网络），建议在路由器改到 ${1} 信道组，频宽 80MHz。"
    fi
  fi
fi

# 链路质量
set -- $GWP; GW_LOSS="${1:-}"; GW_AVG="${2:-}"; GW_JIT="${5:-}"
set -- $P_ALI; CN_LOSS="${1:-}"; CN_AVG="${2:-}"
WIFI_BAD=0
if [ -n "$GWP" ]; then
  if [ "$GW_LOSS" = "100" ]; then
    advice 3 "诊断" "网关（路由器）不回应 ping，无法单独评估 WiFi 段质量。"
  elif num_ge "$GW_LOSS" 2 || num_ge "$GW_AVG" 15 || num_ge "$GW_JIT" 10; then
    WIFI_BAD=1
    advice 1 "稳定性" "到路由器的延迟/丢包异常（平均 ${GW_AVG}ms，丢包 ${GW_LOSS}%，抖动 ${GW_JIT}ms）。问题出在 WiFi 这一段（信号、信道干扰或路由器负载），与运营商无关。优先处理信号/信道/频段建议，也可重启路由器、升级固件。"
  fi
fi
if [ "$CN_LOSS" = "100" ]; then
  advice 1 "连通性" "无法 ping 通国内公共节点 223.5.5.5。若网页也打不开，请检查光猫/路由器指示灯或联系运营商。"
elif [ $WIFI_BAD -eq 0 ] && { num_ge "$CN_LOSS" 2 || num_ge "$CN_AVG" 60; }; then
  advice 1 "运营商" "WiFi 段正常，但到外网质量差（223.5.5.5 平均 ${CN_AVG}ms，丢包 ${CN_LOSS}%）。问题在上游：家庭网络看光猫/运营商；公司网络请 IT 查看出口带宽和防火墙：重启光猫；检查光信号；高峰期持续如此可报修检测光衰。"
fi

BLOAT=""
if [ -n "$LOADED" ]; then
  set -- $LOADED; L_AVG="${2:-}"
  IDLE="$CN_AVG"; [ "$BB_USED" = "$GW" ] && IDLE="$GW_AVG"
  if [ "$L_AVG" != "-" ] && [ -n "$IDLE" ] && [ "$IDLE" != "-" ]; then
    BLOAT=$(awk -v a="$L_AVG" -v b="$IDLE" 'BEGIN{printf "%.1f", a-b}')
    if num_ge "$BLOAT" 100; then
      advice 1 "延迟" "下载时延迟暴涨 ${BLOAT}ms（Bufferbloat）。这就是「有人下载/看视频时游戏、视频会议就卡」的原因。在路由器开启智能 QoS；OpenWrt 用 SQM + cake，带宽设为实测值的 85–95%。"
    elif num_ge "$BLOAT" 30; then
      advice 2 "延迟" "下载时延迟增加 ${BLOAT}ms（轻度 Bufferbloat）。在意游戏/通话体验可在路由器开启 QoS（OpenWrt 用 SQM + cake）。"
    fi
  fi
fi

if [ -s "$DNSRES" ]; then
  SYS_MED=$(awk -F'\t' '/^当前系统DNS/{split($2,a," "); if(a[1]!="-") print a[1]}' "$DNSRES" | sort -n | head -1)
  SYS_FAIL=$(awk -F'\t' '/^当前系统DNS/{split($2,a," "); f+=a[2]} END{print f+0}' "$DNSRES")
  BEST_LINE=$(awk -F'\t' '!/^当前系统DNS/{split($2,a," "); if(a[1]!="-" && a[2]<=1) print a[1] "\t" $1}' "$DNSRES" | sort -n | head -2)
  BEST_MED=$(printf '%s\n' "$BEST_LINE" | head -1 | cut -f1)
  BEST_NAME=$(printf '%s\n' "$BEST_LINE" | head -1 | cut -f2)
  SECOND_NAME=$(printf '%s\n' "$BEST_LINE" | sed -n 2p | cut -f2)
  if [ -n "$BEST_MED" ] && { [ -z "$SYS_MED" ] || [ "$SYS_FAIL" -ge 2 ] || num_ge "$(awk -v a="$SYS_MED" -v b="$BEST_MED" 'BEGIN{print a-b}')" 15; }; then
    advice 2 "DNS" "当前系统 DNS 偏慢或不稳定。测试中最快的是 ${BEST_NAME}（中位数 ${BEST_MED}ms），备用可选 ${SECOND_NAME}。建议在路由器里修改（全家生效）。"
  fi
fi
if [ -n "$HIJACK" ]; then
  case "$HIJACK" in
    198.18.*|198.19.*) advice 3 "诊断" "检测到 198.18.x.x 的 fake-ip 结果，说明本机正在使用代理/TUN 类软件接管 DNS，DNS 与延迟结果会受其影响。" ;;
    *) advice 1 "隐私" "检测到 DNS 劫持：查询不存在的域名竟返回了 IP（${HIJACK}）。运营商或路由器在篡改 DNS 结果。请改用公共 DNS 并开启 DoH/DoT 加密。" ;;
  esac
fi
advice 3 "隐私" "DNS 查询默认是明文的，运营商和同一 WiFi 下的人能看到你访问的网站域名。如尚未开启，建议启用加密 DNS：浏览器开启「安全 DNS」最简单；macOS 可安装 DoH 描述文件；Linux 可用 systemd-resolved 的 DNSOverTLS。"

if [ "$OS" = "Darwin" ]; then
  case "$FW" in *disabled*|*"State = 0"*) advice 2 "安全" "macOS 防火墙未开启。在 系统设置 → 网络 → 防火墙 中开启；常用公共 WiFi 可再开启「隐身模式」。" ;; esac
  advice 3 "隐私" "在 系统设置 → Wi-Fi → 当前网络「详细信息」中将「专用 Wi-Fi 地址」设为「轮替」，防止公共 WiFi 通过 MAC 追踪你。"
else
  [ -z "$FW" ] && advice 2 "安全" "未检测到正在运行的防火墙（ufw/firewalld/nftables）。笔记本常连公共 WiFi 时建议启用，如：sudo ufw enable。"
  case "$CLONED_MAC" in random|stable) : ;; *) [ -n "$WIFI_IF" ] && advice 3 "隐私" "当前 WiFi 连接使用真实 MAC 地址。可开启随机 MAC：nmcli con modify <连接名> wifi.cloned-mac-address stable（每个网络固定一个随机地址），公共网络可用 random。" ;; esac
fi
[ -n "$PAC" ] && advice 2 "安全" "系统设置了 PAC 自动代理脚本：${PAC}。请确认是你自己或公司设置的；来历不明的 PAC 可能被用来劫持流量。"
[ -n "$PROXY" ] && [ -z "$PAC" ] && advice 3 "诊断" "检测到系统/环境代理已启用，测速结果会经过该代理。请确认是你自己设置的。"
[ -n "$VPNIF" ] && advice 3 "诊断" "检测到 VPN/虚拟网卡（${VPNIF}），测速与延迟会受影响；判断 WiFi 本身质量时建议先关闭再测。"
if [ -z "$V6" ]; then
  advice 3 "IPv6" "本机没有公网 IPv6 地址。国内运营商普遍已支持 IPv6，可在光猫/路由器开启「IPv4/IPv6 双栈」，部分视频、下载应用会更快更稳。"
elif [ "$V6LOSS" = "100" ]; then
  advice 2 "IPv6" "本机有 IPv6 地址但 IPv6 不通，会导致部分网站「先等 IPv6 超时再回落」，表现为偶尔要等几秒才打开。请修复路由器 IPv6 配置或暂时关闭 IPv6。"
elif [ "${V6TEMP:-0}" = "0" ]; then
  advice 3 "隐私" "未发现 IPv6 临时地址（隐私扩展），你的 IPv6 地址可能长期不变，网站可借此追踪你。"
fi
if [ -n "$PMTU" ] && [ "$PMTU" -lt 1400 ]; then
  advice 3 "MTU" "路径 MTU 只有 ${PMTU}，偏低。如遇个别网站「能连上但加载不出来」，可在路由器把 WAN 口 MTU 设为 ${PMTU}。"
fi
advice 3 "安全" "路由器侧：修改默认管理密码、关闭 WPS、关闭远程（WAN 口）管理、及时升级固件；智能家居/摄像头放到独立的访客网络。"

# ============================================================
# 输出报告
# ============================================================
out "WiFi / 网络环境诊断报告"
out "生成时间：$(date '+%Y-%m-%d %H:%M:%S')    系统：$OS $(uname -r)"
out "说明：MAC/BSSID 已打码；报告只保存在本机。分享前请自行检查是否含不想公开的信息（如 WiFi 名称）。"

section "一、WiFi 连接"
out "网络名称(SSID)：${SSID:-—}"
out "信号强度：${RSSI:-—} dBm${RSSI_EST:-}${NOISE:+   噪声 $NOISE dBm}${SIGPCT:+   ($SIGPCT%)}"
out "频段 / 信道：${BAND:-—} / ${CHANNEL:-—}"
out "协议：${PHY:-—}    速率：${RATE:-—}"
out "加密：${SECURITY:-—}"
[ -n "${SUPPORTED:-}" ] && out "网卡支持：$SUPPORTED"

section "二、信道拥挤度（附近信号 ≥ -80 dBm 的其他网络）"
if [ -n "$CHANREPORT" ]; then out "$CHANREPORT"; else out "未获取到附近网络扫描结果（macOS 可能需要先点开 WiFi 菜单让系统扫描一次）。"; fi
if [ -s "$NEIGHBORS" ]; then
  out "全部接入点（频段 信道×数量）：$(awk '{print $1, $2}' "$NEIGHBORS" | sort -k1,1 -k2,2n | uniq -c | awk '{printf "%s 信道%s×%d  ", $2, $3, $1}')"
fi

section "三、IP / DNS / 系统设置"
out "WiFi 接口：${WIFI_IF:-—}    网关：${GW:-—}    本地 MTU：${MTU_LOCAL:-—}    路径 MTU：${PMTU:-未测出}"
out "系统 DNS：${SYSDNS:-—}"
out "IPv6：$([ -n "$V6" ] && echo "有公网地址，连通性丢包 ${V6LOSS:-?}%" || echo "无公网地址")"
out "防火墙：${FW:-未检测到} ${STEALTH:-}"
out "代理：${PROXY:-无}${PAC:+   PAC: $PAC}"
out "VPN/虚拟网卡：${VPNIF:-无}"

section "四、延迟 / 丢包 / 抖动"
out "$(printf '%-22s %8s %8s %8s %8s %8s' '目标' '丢包%' '平均ms' '最小' '最大' '抖动')"
row() { set -- "$1" $2; out "$(printf '%-22s %8s %8s %8s %8s %8s' "$1" "$2" "$3" "$4" "$5" "$6")"; }
[ -n "$GWP" ] && row "网关($GW)" "$GWP"
row "阿里 223.5.5.5" "$P_ALI"
row "腾讯 119.29.29.29" "$P_TX"
row "114 114.114.114.114" "$P_114"
row "Cloudflare 1.1.1.1" "$P_CF"
row "Google 8.8.8.8" "$P_GG"
out "参考：网关 <5ms 且不丢包为优；国内节点 <30ms 为优；抖动 <5ms 适合游戏/通话。（抖动列为标准差）"

section "五、DNS 解析速度（缓存命中后的中位数，越小越好）"
if [ -s "$DNSRES" ]; then
  awk -F'\t' '{split($2,a," "); k=(a[1]=="-")?99999:a[1]; print k "\t" $0}' "$DNSRES" | sort -n | cut -f2- | while IFS="$(printf '\t')" read -r name res; do
    set -- $res; out "$(printf '%-32s 中位数 %6s ms   失败 %s/%s' "$name" "$1" "$2" "$3")"
  done
  out "不存在域名劫持测试：$([ -n "$HIJACK" ] && echo "返回 $HIJACK" || echo "未发现劫持")"
else
  out "未安装 dig，已跳过（Linux 可安装 dnsutils / bind-utils 后重跑）。"
fi

section "六、下载测速"
if [ $QUICK -eq 1 ]; then out "已跳过（--quick）。"
else
  out "国内 CDN：${DL_CN:-失败} Mbps  ${DL_CN_URL:+来源 $(printf '%s' "$DL_CN_URL" | awk -F/ '{print $3}')}"
  out "国际 Cloudflare：${DL_INTL:-失败} Mbps"
  [ -n "$LOADED" ] && { set -- $LOADED; out "下载时延迟（${BB_USED:-—}）：平均 ${2}ms，丢包 ${1}%   空闲→负载 增加：${BLOAT:-—}ms"; }
  out "说明：这是粗测（4 线程），准确测速请用 speedtest.cn 或运营商官方测速，并对比网线直连与 WiFi 的结果。"
fi

section "七、优化与隐私建议（按优先级）"
sort -s -t"$(printf '\t')" -k1,1n "$ADVICE" | awk -F'\t' '{lab=($1==1)?"【高】":(($1==2)?"【中】":"【可选】"); printf "%d. %s[%s] %s\n\n", NR, lab, $2, $3}' | mask | tee -a "$REPORT"

DEST="$HOME/Desktop"; [ -d "$DEST" ] || DEST="$HOME"
FILE="$DEST/WiFi诊断报告_$(date +%Y%m%d_%H%M%S).txt"
cp "$REPORT" "$FILE"
printf '\n报告已保存：%s\n可把报告内容发给 Claude 做进一步分析。\n' "$FILE" >&2
