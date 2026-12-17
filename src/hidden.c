#include "hidden.h"
#include "messages.h"
#include "peerlookup.h"

#include <linux/random.h>
#include <linux/smp.h>
#include <linux/timex.h>

DEFINE_PER_CPU(u64, fast_rng_state);

void fast_rng_init(void)
{
	int cpu;
	for_each_possible_cpu(cpu) {
		u64 seed = 0;
		get_random_bytes(&seed, sizeof(seed));
		seed ^= (u64)get_cycles() ^ ((u64)(cpu + 1) * 0x9E3779B97F4A7C15ULL);
		if (unlikely(seed == 0)) seed = 0xDEADBEEFCAFEBABEULL;
		per_cpu(fast_rng_state, cpu) = seed;
	}
}

static void xor_mac2(void *skb, size_t len, u32 zero, u32 *mask)
{
    u32 *ptr = (u32 *)((u8 *)skb + len - 16);
    ptr[0] ^= zero^mask[4];
    ptr[1] ^= zero^mask[5];
    ptr[2] ^= zero^mask[6];
    ptr[3] ^= zero^mask[7];
}

static void xor_init(void *skb, u32 *mask)
{
    u32 *ptr = (u32 *)(skb);
    u32 zero = ptr[0]^mask[0];
    ptr[1] ^= zero^mask[1];
    xor_mac2(skb, sizeof(struct message_handshake_initiation), zero, mask);
}

static void xor_resp(void *skb, u32 *mask)
{
    u32 *ptr = (u32 *)(skb);
    u32 zero = ptr[0]^mask[0];
    ptr[1] ^= zero^mask[1];
    ptr[2] ^= zero^mask[2];
    xor_mac2(skb, sizeof(struct message_handshake_response), zero, mask);
}

static void xor_cook(void *skb, u32 *mask)
{
    u32 *ptr = (u32 *)(skb);
    u32 zero = ptr[0]^mask[0];
    ptr[1] ^= zero^mask[1];
}

static void xor_data(void *skb, u32 *mask)
{
    u32 *ptr = (u32 *)(skb);
    u32 zero = ptr[0]^mask[0];
    ptr[1] ^= zero^mask[1];
    ptr[2] ^= zero^mask[2];
    ptr[3] ^= zero^mask[3];
}

static void xor_head(struct quic_like *quic, u8 *mask)
{
    quic->flags = (quic->flags&0xF0)|((quic->flags^mask[3])&0x0F);
    quic->noize ^= mask[7];
}

size_t prepare_skb_hidden(struct sk_buff *skb, struct wg_device *wg) 
{
    int type;
    u8 hlen = 0;
    struct quic_like *quic;

    if (unlikely(!pskb_may_pull(skb, sizeof(struct quic_like))))
        return ERROR_HIDDEN_LEN;

    quic = (struct quic_like *)(skb->data);

    xor_head(quic, wg->static_identity.static_public);

    if (unlikely((quic->flags & 0xE0) != 0x40))
        return ERROR_HIDDEN_LEN;

    if (likely((quic->flags & 1) == 0))
    {
        type = MESSAGE_DATA;

        if (unlikely(!pskb_may_pull(skb, sizeof(struct message_data))))
            return ERROR_HIDDEN_LEN;

        xor_data(skb->data, (u32 *)wg->static_identity.static_public);
    }
    else
    {
        type = (quic->noize)>>6;
        hlen = sizeof(struct quic_like) + ((quic->noize)&HIDDEN_NOIZE);

        if (unlikely(!pskb_may_pull(skb, hlen)))
            return ERROR_HIDDEN_LEN;

        skb_pull(skb, hlen);

        if (likely(type == 0))
        {
            if (unlikely(!pskb_may_pull(skb, sizeof(struct message_data))))
                return ERROR_HIDDEN_LEN;
            xor_data(skb->data, (u32 *)wg->static_identity.static_public);
            type = MESSAGE_DATA;
        }
        else
        {
            switch (type) {
                case MESSAGE_HANDSHAKE_INITIATION:
                    if (unlikely(!pskb_may_pull(skb, sizeof(struct message_handshake_initiation))))
                        return ERROR_HIDDEN_LEN;
                    xor_init(skb->data, (u32 *)wg->static_identity.static_public);
                    break;

                case MESSAGE_HANDSHAKE_RESPONSE:
                    if (unlikely(!pskb_may_pull(skb, sizeof(struct message_handshake_response))))
                        return ERROR_HIDDEN_LEN;
                    xor_resp(skb->data, (u32 *)wg->static_identity.static_public);
                    break;

                case MESSAGE_HANDSHAKE_COOKIE:
                    if (unlikely(!pskb_may_pull(skb, sizeof(struct message_handshake_cookie))))
                        return ERROR_HIDDEN_LEN;
                    xor_cook(skb->data, (u32 *)wg->static_identity.static_public);
                    break;
            }
        }
    }

    *(__le32 *)skb->data = cpu_to_le32(type);

    return hlen;
}


void skb_push_hidden_handshake(void *skb, void *buffer, struct wg_peer *peer)
{
    struct quic_like *quic;
    u8 hlen;
    u8 type = *(u8 *)buffer;
    u64 r = fast_rand_u64();
    
    *(u32 *)buffer = (u32)(r >> 32);
    hlen = (u8)(r & HIDDEN_NOIZE);
    quic = (struct quic_like *)skb_push(skb, sizeof(struct quic_like) + hlen);
    if (hlen > 0) fast_rand_bytes(((u8 *)quic)+sizeof(struct quic_like), hlen);
    quic->flags = ((r >> 16) & 0x1E) | 0x41;
    quic->noize = (type << 6) | hlen;

    switch (type) {
        case MESSAGE_HANDSHAKE_INITIATION:
            xor_init(buffer, (u32 *)peer->handshake.remote_static);
            break;

        case MESSAGE_HANDSHAKE_RESPONSE:
            xor_resp(buffer, (u32 *)peer->handshake.remote_static);
            break;

        case MESSAGE_HANDSHAKE_COOKIE:
            xor_cook(buffer, (u32 *)peer->handshake.remote_static);
            break;
    }

    xor_head(quic, peer->handshake.remote_static);
}

bool skb_push_hidden_handshake_cookie(void *skb, void *buffer, struct wg_device *wg)
{
    struct wg_peer *peer = NULL;

	if (unlikely(!wg_index_hashtable_lookup(wg->index_hashtable,
            INDEX_HASHTABLE_HANDSHAKE | INDEX_HASHTABLE_KEYPAIR,
            ((struct message_handshake_cookie *)buffer)->receiver_index, &peer)))
		return false;
    
    skb_push_hidden_handshake(skb, buffer, peer);
    wg_peer_put(peer);
    return true;
}

void skb_push_hidden_data(struct sk_buff *skb, struct wg_peer *peer, unsigned int data_len)
{
    u8 *buffer = (u8 *)(skb->data);
    struct quic_like *quic = (struct quic_like *)buffer;
    u8 hlen;
    u64 r;

    if (unlikely(!pskb_may_pull(skb, sizeof(struct message_data))))
        return;

    r = fast_rand_u64();
    *(u32 *)buffer = (u32)(r >> 32);
    
    if (data_len > 896) 
    {
        quic->flags = (*(u32 *)buffer & 0x1E) | 0x40;
    }
    else
    {
        hlen = (u8)(r & HIDDEN_NOIZE);
        quic = (struct quic_like *)skb_push(skb, sizeof(struct quic_like)+hlen);
        if (hlen > 0) fast_rand_bytes(((u8 *)quic)+sizeof(struct quic_like), hlen);
        quic->flags = ((r >> 16) & 0x1E) | 0x41;
        quic->noize = hlen;
    }

    xor_data(buffer, (u32 *)peer->handshake.remote_static);
    xor_head(quic, peer->handshake.remote_static);
}
