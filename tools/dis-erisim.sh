#!/bin/bash
# Ev bağlantısının mail sunucusu gibi dışa açık servislere uygunluğunu sınar: dış IP, ters DNS,
# alanın MX/SPF/DMARC kayıtları, giden 25 (ISS engeli) ve statik IP'ye 25/587/993/443 erişimi.
# Bir şey değiştirmez, yalnızca okur ve bağlanmayı dener.
#   bash tools/dis-erisim.sh [alan] [statik IP]
#   bash tools/dis-erisim.sh ornek.com 85.x.x.x
# Statik IP verilmezse tespit edilen dış IP kullanılır.
#
# Dikkat: içeriden kendi dış IP'nize bağlanmak hairpin NAT (NAT reflection) yüzünden yanıltır.
# Modem/firewall yansıtıyorsa port dışarıya kapalıyken burada "açık" görünür, yansıtmıyorsa
# dışarıya açıkken "kapalı" görünür. Bu yüzden gelen erişim ayrıca check-host.net'in dış
# düğümlerinden sınanır; asıl karar o sonuçtur.
set -uo pipefail

domain=${1:-}
static_ip=${2:-}
probe_ports=(25 587 993 443)

ok()   { printf '  \e[32mTAMAM\e[0m  %s\n' "$*"; }
bad()  { printf '  \e[31mSORUN\e[0m  %s\n' "$*"; }
warn() { printf '  \e[33mUYARI\e[0m  %s\n' "$*"; }
info() { printf '         %s\n' "$*"; }
head_() { printf '\n== %s\n' "$*"; }

# tcp HOST PORT: bağlantı kurulabiliyorsa 0 döner, karşılama satırını $banner'a yazar.
tcp() {
    banner=$(timeout 8 bash -c "exec 3<>/dev/tcp/$1/$2 && timeout 4 head -c 200 <&3" 2>/dev/null | head -n1 | tr -d '\r')
    timeout 8 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null
}

head_ "Dış IP"
ips=()
for url in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
    ip=$(curl -4 -fsS --max-time 8 "$url" 2>/dev/null | tr -d '[:space:]')
    [ -n "$ip" ] && ips+=("$ip") && info "$url -> $ip"
done
public_ip=${ips[0]:-}
if [ -z "$public_ip" ]; then
    bad "dış IP tespit edilemedi (internet erişimi yok mu?)"
elif [ "$(printf '%s\n' "${ips[@]}" | sort -u | wc -l)" -gt 1 ]; then
    warn "servisler farklı IP döndürdü: ${ips[*]} (çoklu çıkış ya da CGNAT olabilir)"
else
    ok "dış IP: $public_ip"
fi
case $public_ip in
    100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*)
        bad "$public_ip CGNAT bloğunda (100.64.0.0/10): gelen bağlantı alınamaz" ;;
esac
wan=$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'src \K\S+')
info "bu makinenin çıkış adresi: ${wan:-?} (özelse araya NAT giriyor, port yönlendirme gerekir)"

target=${static_ip:-$public_ip}
if [ -n "$static_ip" ]; then
    if [ "$static_ip" = "$public_ip" ]; then
        ok "statik IP ($static_ip) dış IP ile aynı: trafik statik IP'den çıkıyor"
    else
        bad "statik IP ($static_ip) ile dış IP ($public_ip) farklı: statik IP henüz bu hatta tanımlı değil"
    fi
fi

head_ "Ters DNS (PTR) - $target"
ptr=$(dig +short -x "$target" | sed 's/\.$//' | head -n1)
if [ -z "$ptr" ]; then
    bad "PTR kaydı yok: Gmail/Outlook bu IP'den gelen maili reddeder ya da spam sayar"
    info "Superonline'dan PTR'yi mail.<alan> olarak tanımlamasını isteyin"
else
    info "PTR: $ptr"
    fwd=$(dig +short A "$ptr" | grep -E '^[0-9.]+$')
    if grep -qxF "$target" <<<"$fwd"; then
        ok "ileri-geri DNS uyumlu (FCrDNS): $ptr -> $target"
    else
        bad "$ptr ileri yönde $target'e çözülmüyor (${fwd:-kayıt yok}): FCrDNS başarısız"
    fi
    if grep -qiE 'dynamic|dyn|dsl|pool|dial|cable|static\.[0-9]|[0-9]+[-.][0-9]+[-.][0-9]+' <<<"$ptr"; then
        warn "PTR ev/genel ISS adına benziyor; mail için mail.<alan> gibi bir ad gerekir"
    fi
    if [ -n "$domain" ] && [[ $ptr != *"$domain" ]]; then
        warn "PTR $domain altında değil"
    fi
fi

if [ -n "$domain" ]; then
    head_ "DNS kayıtları - $domain"
    mx=$(dig +short MX "$domain" | sort -n)
    if [ -z "$mx" ]; then
        bad "MX kaydı yok"
    else
        while read -r pri host; do
            host=${host%.}
            a=$(dig +short A "$host" | grep -E '^[0-9.]+$' | tr '\n' ' ')
            info "MX $pri $host -> ${a:-çözülmüyor}"
            if grep -qw -- "$target" <<<"$a"; then ok "MX $host statik IP'yi gösteriyor"
            else warn "MX $host $target'i göstermiyor"; fi
        done <<<"$mx"
    fi
    spf=$(dig +short TXT "$domain" | tr -d '"' | grep -i '^v=spf1')
    if [ -z "$spf" ]; then
        bad "SPF kaydı yok"
    else
        info "SPF: $spf"
        if grep -qE "ip4:$target(/32)?( |$)| mx( |$)| a( |$)" <<<"$spf"; then ok "SPF statik IP'yi (ip4/mx/a ile) kapsıyor olabilir"
        else warn "SPF içinde ip4:$target, mx ya da a yok"; fi
        [ "$(wc -l <<<"$spf")" -gt 1 ] && bad "birden fazla SPF kaydı var (geçersiz)"
    fi
    dmarc=$(dig +short TXT "_dmarc.$domain" | tr -d '"')
    if [ -n "$dmarc" ]; then ok "DMARC: $dmarc"; else warn "DMARC kaydı yok"; fi
fi

head_ "Giden bağlantılar (bu makineden dışarıya)"
if tcp gmail-smtp-in.l.google.com 25; then
    ok "giden 25 açık: gmail-smtp-in.l.google.com:25 -> ${banner:-karşılama okunamadı}"
else
    bad "giden 25 kapalı: ISS (Superonline) 25'i engelliyor olabilir; statik IP'de kaldırılmasını isteyin"
fi
for hp in smtp.gmail.com:587 smtp.gmail.com:465 imap.gmail.com:993 www.google.com:443; do
    if tcp "${hp%:*}" "${hp#*:}"; then ok "giden $hp açık"; else bad "giden $hp kapalı"; fi
done

if [ -n "$target" ]; then
    head_ "Statik IP'ye içeriden bağlantı - $target (hairpin NAT: YANILTICI OLABİLİR)"
    for p in "${probe_ports[@]}"; do
        if tcp "$target" "$p"; then info "$p açık ${banner:+-> $banner}"
        else info "$p kapalı/yanıtsız"; fi
    done
    warn "bu sonuçlar karar için kullanılmamalı; aşağıdaki dış tarama esastır"

    head_ "Statik IP'ye dışarıdan bağlantı - $target (check-host.net dış düğümleri)"
    for p in "${probe_ports[@]}"; do
        id=$(curl -fsS --max-time 15 -H 'Accept: application/json' \
            "https://check-host.net/check-tcp?host=$target:$p&max_nodes=3" 2>/dev/null | jq -r '.request_id // empty')
        if [ -z "$id" ]; then warn "$p: check-host.net'e ulaşılamadı"; continue; fi
        res=""
        for _ in 1 2 3 4 5 6; do
            sleep 3
            res=$(curl -fsS --max-time 15 -H 'Accept: application/json' "https://check-host.net/check-result/$id" 2>/dev/null)
            jq -e 'all(.[]; . != null)' <<<"$res" >/dev/null 2>&1 && break
        done
        open=$(jq '[.[] | select(. != null) | .[0] | select(.time != null)] | length' <<<"$res" 2>/dev/null)
        total=$(jq '[.[] | select(. != null)] | length' <<<"$res" 2>/dev/null)
        if [ "${open:-0}" -gt 0 ]; then ok "$p dışarıdan açık ($open/$total düğüm bağlandı)"
        else bad "$p dışarıdan kapalı (0/${total:-0} düğüm bağlandı)"; fi
    done
    info "ayrıntı: https://check-host.net/check-tcp?host=$target:25"
fi
