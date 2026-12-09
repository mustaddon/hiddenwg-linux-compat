#ifndef _WG_HIDDEN_H
#define _WG_HIDDEN_H

#include "device.h"
#include "peer.h"

#include <linux/types.h>
#include <linux/percpu.h>
#include <linux/string.h>


size_t prepare_skb_hidden(struct sk_buff *skb, struct wg_device *wg);

bool skb_push_hidden_handshake_cookie(void *skb, void *buffer, struct wg_device *wg);

void skb_push_hidden_handshake(void *skb, void *buffer, struct wg_peer *peer);

void skb_push_hidden_data(struct sk_buff *skb, struct wg_peer *peer, unsigned int data_len);

struct quic_short_like {
	u8 flags;
	u8 noize;
} __attribute__((packed));

#define	ERROR_HIDDEN_LEN 0xFFFF
#define HIDDEN_NOIZE 63 // WARNING: HIDDEN_HEADER_LEN was moved to messages.h
// #define HIDDEN_HEADER_LEN (sizeof(struct quic_short_like) + HIDDEN_NOIZE)


DECLARE_PER_CPU(u64, fast_rng_state);

void fast_rng_init(void);

static inline u64 fast_rand_u64(void)
{
	u64 *state_ptr = &get_cpu_var(fast_rng_state);
	u64 x = *state_ptr;
	x ^= x >> 12;
	x ^= x << 25;
	x ^= x >> 27;
	*state_ptr = x;
	put_cpu_var(fast_rng_state);
	return x * 0x2545F4914F6CDD1DULL;
}

static inline u32 fast_rand_u32(void)
{
	return (u32)(fast_rand_u64() >> 32);
}

static inline void fast_rand_bytes(void *buf, size_t len)
{
	u8 *p = (u8 *)buf;
	u64 *state_ptr = &get_cpu_var(fast_rng_state);
	u64 x = *state_ptr;

	while (len >= sizeof(u64)) {
		u64 val;
		x ^= x >> 12;
		x ^= x << 25;
		x ^= x >> 27;
		val = x * 0x2545F4914F6CDD1DULL;
		memcpy(p, &val, sizeof(u64));
		p += sizeof(u64);
		len -= sizeof(u64);
	}

	if (len > 0) {
		u64 rem;
		x ^= x >> 12;
		x ^= x << 25;
		x ^= x >> 27;
		rem = x * 0x2545F4914F6CDD1DULL;
		memcpy(p, &rem, len);
	}

	*state_ptr = x;
	put_cpu_var(fast_rng_state);
}

#endif 