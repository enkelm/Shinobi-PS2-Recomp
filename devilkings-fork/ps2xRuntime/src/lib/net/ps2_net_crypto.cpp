// LOCAL PATCH (online co-op, 2026-11-29): the session's encryption (online_coop_plan.md, "Encryption"), with Windows'
// own BCrypt: no extra library. Each side puts a random 32-byte share in its code; the key is SHA-256(host share ||
// guest share); every packet is AES-256-GCM sealed (a lost / forged packet fails its tag and is dropped).
#include "ps2_net_crypto.h"

#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <bcrypt.h>
#pragma comment(lib, "bcrypt.lib")
#elif defined(__APPLE__)
#include <CommonCrypto/CommonCryptor.h>
#include <CommonCrypto/CommonDigest.h>
#include <Security/SecRandom.h>
#endif

#include <cstring>

namespace ps2x::net
{
#if defined(_WIN32)
    bool randomBytes(uint8_t *out, size_t size)
    {
        return BCRYPT_SUCCESS(BCryptGenRandom(nullptr, out, static_cast<ULONG>(size), BCRYPT_USE_SYSTEM_PREFERRED_RNG));
    }

    bool sha256(const uint8_t *data, size_t size, uint8_t out[32])
    {
        return BCRYPT_SUCCESS(BCryptHash(BCRYPT_SHA256_ALG_HANDLE, nullptr, 0, const_cast<PUCHAR>(data),
                                         static_cast<ULONG>(size), out, 32));
    }

    Aead::~Aead() { clear(); }

    void Aead::clear()
    {
        std::lock_guard<std::mutex> lock(m_mutex);
        if (m_key)
            BCryptDestroyKey(static_cast<BCRYPT_KEY_HANDLE>(m_key));
        if (m_alg)
            BCryptCloseAlgorithmProvider(static_cast<BCRYPT_ALG_HANDLE>(m_alg), 0);
        m_key = nullptr;
        m_alg = nullptr;
    }

    bool Aead::setKey(const uint8_t key[32])
    {
        clear();
        std::lock_guard<std::mutex> lock(m_mutex);
        BCRYPT_ALG_HANDLE alg = nullptr;
        if (!BCRYPT_SUCCESS(BCryptOpenAlgorithmProvider(&alg, BCRYPT_AES_ALGORITHM, nullptr, 0)))
            return false;
        if (!BCRYPT_SUCCESS(BCryptSetProperty(alg, BCRYPT_CHAINING_MODE, reinterpret_cast<PUCHAR>(const_cast<wchar_t *>(BCRYPT_CHAIN_MODE_GCM)),
                                              sizeof(BCRYPT_CHAIN_MODE_GCM), 0)))
        {
            BCryptCloseAlgorithmProvider(alg, 0);
            return false;
        }
        BCRYPT_KEY_HANDLE handle = nullptr;
        if (!BCRYPT_SUCCESS(BCryptGenerateSymmetricKey(alg, &handle, nullptr, 0, const_cast<PUCHAR>(key), 32, 0)))
        {
            BCryptCloseAlgorithmProvider(alg, 0);
            return false;
        }
        m_alg = alg;
        m_key = handle;
        return true;
    }

    bool Aead::seal(const uint8_t nonce[12], const uint8_t *in, size_t size, uint8_t *out, uint8_t tag[16])
    {
        std::lock_guard<std::mutex> lock(m_mutex);
        if (!m_key)
            return false;
        BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO info;
        BCRYPT_INIT_AUTH_MODE_INFO(info);
        info.pbNonce = const_cast<PUCHAR>(nonce);
        info.cbNonce = 12;
        info.pbTag = tag;
        info.cbTag = 16;
        ULONG written = 0;
        return BCRYPT_SUCCESS(BCryptEncrypt(static_cast<BCRYPT_KEY_HANDLE>(m_key), const_cast<PUCHAR>(in), static_cast<ULONG>(size),
                                            &info, nullptr, 0, out, static_cast<ULONG>(size), &written, 0));
    }

    bool Aead::open(const uint8_t nonce[12], const uint8_t *in, size_t size, const uint8_t tag[16], uint8_t *out)
    {
        std::lock_guard<std::mutex> lock(m_mutex);
        if (!m_key)
            return false;
        BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO info;
        BCRYPT_INIT_AUTH_MODE_INFO(info);
        info.pbNonce = const_cast<PUCHAR>(nonce);
        info.cbNonce = 12;
        info.pbTag = const_cast<PUCHAR>(tag);
        info.cbTag = 16;
        ULONG written = 0;
        return BCRYPT_SUCCESS(BCryptDecrypt(static_cast<BCRYPT_KEY_HANDLE>(m_key), const_cast<PUCHAR>(in), static_cast<ULONG>(size),
                                            &info, nullptr, 0, out, static_cast<ULONG>(size), &written, 0));
    }
#elif defined(__APPLE__)
    namespace
    {
        struct AppleAesGcmKey
        {
            CCCryptorRef ecb = nullptr;
            uint8_t h[16] = {};
        };

        void aesBlock(CCCryptorRef ecb, const uint8_t in[16], uint8_t out[16])
        {
            size_t moved = 0;
            CCCryptorUpdate(ecb, in, 16, out, 16, &moved);
        }

        // GF(2^128) multiplication per NIST SP 800-38D (polynomial x^128 + x^7 + x^2 + x + 1).
        void ghashMul(uint8_t x[16], const uint8_t h[16])
        {
            uint64_t vh = 0, vl = 0;
            for (int i = 0; i < 8; ++i)
            {
                vh = (vh << 8) | h[i];
                vl = (vl << 8) | h[i + 8];
            }
            uint64_t zh = 0, zl = 0;
            for (int i = 0; i < 16; ++i)
            {
                for (int bit = 7; bit >= 0; --bit)
                {
                    if ((x[i] >> bit) & 1u)
                    {
                        zh ^= vh;
                        zl ^= vl;
                    }
                    const uint64_t lsb = vl & 1u;
                    vl = (vl >> 1) | (vh << 63);
                    vh >>= 1;
                    if (lsb)
                        vh ^= 0xE100000000000000ULL;
                }
            }
            for (int i = 7; i >= 0; --i)
            {
                x[i] = static_cast<uint8_t>(zh & 0xFFu);
                zh >>= 8;
                x[i + 8] = static_cast<uint8_t>(zl & 0xFFu);
                zl >>= 8;
            }
        }

        void computeGhash(const uint8_t h[16], const uint8_t *ct, size_t size, uint8_t out[16])
        {
            std::memset(out, 0, 16);
            size_t off = 0;
            while (off < size)
            {
                const size_t chunk = (size - off) < 16 ? (size - off) : 16;
                for (size_t i = 0; i < chunk; ++i)
                    out[i] ^= ct[off + i];
                ghashMul(out, h);
                off += chunk;
            }
            // Length block: 64-bit bitlen(AAD=0) || 64-bit bitlen(ct)
            const uint64_t ctBits = static_cast<uint64_t>(size) * 8ULL;
            for (int i = 0; i < 8; ++i)
                out[8 + i] ^= static_cast<uint8_t>((ctBits >> (56 - i * 8)) & 0xFFu);
            ghashMul(out, h);
        }

        void gctr(CCCryptorRef ecb, const uint8_t nonce[12], const uint8_t *in, size_t size, uint8_t *out)
        {
            uint8_t counter[16] = {};
            std::memcpy(counter, nonce, 12);
            uint32_t ctr = 2u; // J0 uses counter=1; payload starts at counter=2
            size_t off = 0;
            uint8_t ks[16];
            while (off < size)
            {
                counter[12] = static_cast<uint8_t>((ctr >> 24) & 0xFFu);
                counter[13] = static_cast<uint8_t>((ctr >> 16) & 0xFFu);
                counter[14] = static_cast<uint8_t>((ctr >> 8) & 0xFFu);
                counter[15] = static_cast<uint8_t>(ctr & 0xFFu);
                ++ctr;
                aesBlock(ecb, counter, ks);
                const size_t chunk = (size - off) < 16 ? (size - off) : 16;
                for (size_t i = 0; i < chunk; ++i)
                    out[off + i] = in[off + i] ^ ks[i];
                off += chunk;
            }
        }
    }

    bool randomBytes(uint8_t *out, size_t size)
    {
        return SecRandomCopyBytes(kSecRandomDefault, size, out) == errSecSuccess;
    }

    bool sha256(const uint8_t *data, size_t size, uint8_t out[32])
    {
        CC_SHA256(data, static_cast<CC_LONG>(size), out);
        return true;
    }

    Aead::~Aead() { clear(); }

    void Aead::clear()
    {
        std::lock_guard<std::mutex> lock(m_mutex);
        if (auto *k = static_cast<AppleAesGcmKey *>(m_key))
        {
            if (k->ecb)
                CCCryptorRelease(k->ecb);
            delete k;
        }
        m_key = nullptr;
        m_alg = nullptr;
    }

    bool Aead::setKey(const uint8_t key[32])
    {
        clear();
        std::lock_guard<std::mutex> lock(m_mutex);
        CCCryptorRef ecb = nullptr;
        if (CCCryptorCreate(kCCEncrypt, kCCAlgorithmAES, kCCOptionECBMode, key, kCCKeySizeAES256, nullptr, &ecb) != kCCSuccess)
            return false;
        auto *k = new AppleAesGcmKey();
        k->ecb = ecb;
        const uint8_t zero[16] = {};
        aesBlock(k->ecb, zero, k->h);
        m_key = k;
        return true;
    }

    bool Aead::seal(const uint8_t nonce[12], const uint8_t *in, size_t size, uint8_t *out, uint8_t tag[16])
    {
        std::lock_guard<std::mutex> lock(m_mutex);
        auto *k = static_cast<AppleAesGcmKey *>(m_key);
        if (!k || !k->ecb)
            return false;
        gctr(k->ecb, nonce, in, size, out);
        uint8_t s[16];
        computeGhash(k->h, out, size, s);
        uint8_t j0[16] = {};
        std::memcpy(j0, nonce, 12);
        j0[15] = 1;
        uint8_t ej0[16];
        aesBlock(k->ecb, j0, ej0);
        for (int i = 0; i < 16; ++i)
            tag[i] = s[i] ^ ej0[i];
        return true;
    }

    bool Aead::open(const uint8_t nonce[12], const uint8_t *in, size_t size, const uint8_t tag[16], uint8_t *out)
    {
        std::lock_guard<std::mutex> lock(m_mutex);
        auto *k = static_cast<AppleAesGcmKey *>(m_key);
        if (!k || !k->ecb)
            return false;
        uint8_t s[16];
        computeGhash(k->h, in, size, s);
        uint8_t j0[16] = {};
        std::memcpy(j0, nonce, 12);
        j0[15] = 1;
        uint8_t ej0[16];
        aesBlock(k->ecb, j0, ej0);
        uint8_t diff = 0;
        for (int i = 0; i < 16; ++i)
            diff |= static_cast<uint8_t>((s[i] ^ ej0[i]) ^ tag[i]);
        if (diff != 0)
            return false;
        gctr(k->ecb, nonce, in, size, out);
        return true;
    }
#else
    bool randomBytes(uint8_t *, size_t) { return false; }
    bool sha256(const uint8_t *, size_t, uint8_t *) { return false; }
    Aead::~Aead() {}
    void Aead::clear() {}
    bool Aead::setKey(const uint8_t *) { return false; }
    bool Aead::seal(const uint8_t *, const uint8_t *, size_t, uint8_t *, uint8_t *) { return false; }
    bool Aead::open(const uint8_t *, const uint8_t *, size_t, const uint8_t *, uint8_t *) { return false; }
#endif
}
