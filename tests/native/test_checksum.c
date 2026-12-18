/* Compare the daemon's IPv6 checksums with a byte-wise Internet checksum. */
#include "checksum.h"
#include <arpa/inet.h>
#include <stdio.h>
#include <string.h>

static uint32_t sum_bytes(const uint8_t *p, size_t len)
{
    uint32_t sum = 0;
    for (; len >= 2; len -= 2, p += 2)
        sum += ((uint32_t)p[0] << 8) | p[1];
    if (len)
        sum += (uint32_t)*p << 8;
    return sum;
}

static int check(const struct ip6_hdr *ip, uint8_t proto, size_t len)
{
    union {
        struct tcphdr tcp;
        struct udphdr udp;
        struct icmp46 icmp;
        uint8_t bytes[128];
    } msg;
    for (size_t i = 0; i < len; ++i)
        msg.bytes[i] = (uint8_t)(i * 73 + len);

    switch (proto) {
    case IPPROTO_TCP:
        tcp_fix_checksum(&msg.tcp, len, NULL, ip);
        break;
    case IPPROTO_UDP:
        udp_fix_checksum(&msg.udp, len, NULL, ip);
        if (!msg.udp.uh_sum)
            return 0;
        break;
    case IPPROTO_ICMPV6:
        icmp_fix_checksum(&msg.icmp, len, ip);
        break;
    default:
        return 0;
    }

    uint32_t sum = sum_bytes(ip->ip6_src.s6_addr, 16) +
                   sum_bytes(ip->ip6_dst.s6_addr, 16) +
                   len + proto + sum_bytes(msg.bytes, len);
    while (sum >> 16)
        sum = (sum & 0xffff) + (sum >> 16);
    return sum == 0xffff;
}

int main(void)
{
    static const uint8_t protocols[] = { IPPROTO_TCP, IPPROTO_UDP, IPPROTO_ICMPV6 };
    union {
        struct ip6_hdr ip;
        uint8_t bytes[sizeof(struct ip6_hdr) + 7];
    } storage;
    unsigned checks = 0;

    /* Bionic packs ip6_hdr. On other hosts respect the native alignment. */
    for (size_t offset = 0; offset < 8; offset += __alignof__(struct ip6_hdr)) {
        for (size_t i = 0; i < sizeof(storage.bytes); ++i)
            storage.bytes[i] = (uint8_t)(i * 31 + 17);
        const struct ip6_hdr *ip = (const struct ip6_hdr *)(storage.bytes + offset);
        for (size_t p = 0; p < sizeof(protocols); ++p) {
            size_t min = protocols[p] == IPPROTO_TCP ? sizeof(struct tcphdr) : 8;
            for (size_t len = min; len <= 128; ++len) {
                if (!check(ip, protocols[p], len)) {
                    fprintf(stderr, "checksum failed: offset=%zu proto=%u len=%zu\n",
                            offset, protocols[p], len);
                    return 1;
                }
                ++checks;
            }
        }
    }

    /* RFC 768 encodes a computed UDP checksum of zero as all ones. */
    static const struct ip6_hdr zero;
    struct udphdr udp;
    memset(&udp, 0, sizeof(udp));
    udp.uh_ulen = htons(sizeof(udp));
    udp.uh_sport = htons(0xffff - 2 * sizeof(udp) - IPPROTO_UDP);
    udp_fix_checksum(&udp, sizeof(udp), NULL, &zero);
    if (udp.uh_sum != 0xffff)
        return 1;
    printf("PASS %u IPv6 checksum checks\n", checks + 1);
    return 0;
}
