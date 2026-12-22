// OpenSSL 3 provider APIs for the legacy Secret Service compatibility group.
// This is not a general-purpose key-exchange protocol. No policy overrides.
#include <stddef.h>
#include <stdint.h>
#include <openssl/bn.h>
#include <openssl/core_names.h>
#include <openssl/dh.h>
#include <openssl/evp.h>
#include <openssl/kdf.h>
#include <openssl/param_build.h>

enum { GROUP_BYTES = 128, KEY_BYTES = 16 };

static EVP_PKEY *group_key(const uint8_t *public_bytes, size_t size, int include_order)
{
    EVP_PKEY *result = NULL;
    EVP_PKEY_CTX *ctx = NULL;
    OSSL_PARAM_BLD *builder = NULL;
    OSSL_PARAM *params = NULL;
    BIGNUM *p = BN_get_rfc2409_prime_1024(NULL);
    BIGNUM *q = BN_new(), *g = BN_new(), *pub = NULL;
    if (!p || !q || !g || !BN_rshift1(q, p) || !BN_set_word(g, 2))
        goto done;
    if (public_bytes) {
        if (size == 0 || size > GROUP_BYTES)
            goto done;
        pub = BN_bin2bn(public_bytes, (int)size, NULL);
        if (!pub)
            goto done;
    }
    builder = OSSL_PARAM_BLD_new();
    if (!builder ||
        !OSSL_PARAM_BLD_push_BN(builder, OSSL_PKEY_PARAM_FFC_P, p) ||
        (include_order && !OSSL_PARAM_BLD_push_BN(builder, OSSL_PKEY_PARAM_FFC_Q, q)) ||
        !OSSL_PARAM_BLD_push_BN(builder, OSSL_PKEY_PARAM_FFC_G, g) ||
        (pub && !OSSL_PARAM_BLD_push_BN(builder, OSSL_PKEY_PARAM_PUB_KEY, pub)))
        goto done;
    params = OSSL_PARAM_BLD_to_param(builder);
    ctx = EVP_PKEY_CTX_new_from_name(NULL, "DH", NULL);
    if (!params || !ctx || EVP_PKEY_fromdata_init(ctx) != 1 ||
        EVP_PKEY_fromdata(ctx, &result, pub ? EVP_PKEY_PUBLIC_KEY : EVP_PKEY_KEY_PARAMETERS, params) != 1) {
        EVP_PKEY_free(result);
        result = NULL;
    }
done:
    EVP_PKEY_CTX_free(ctx);
    OSSL_PARAM_free(params);
    OSSL_PARAM_BLD_free(builder);
    BN_free(pub);
    BN_free(g);
    BN_free(q);
    BN_free(p);
    return result;
}

// Return an ephemeral private key and a fixed-width public value. Public
// bytes are unsigned big-endian; the caller may omit leading zero bytes.
void *rediwm_secret_handshake_create(uint8_t public_bytes[GROUP_BYTES])
{
    EVP_PKEY *params = group_key(NULL, 0, 0), *key = NULL;
    EVP_PKEY_CTX *ctx = params ? EVP_PKEY_CTX_new_from_pkey(NULL, params, NULL) : NULL;
    BIGNUM *pub = NULL;
    unsigned int private_bits = 256;
    OSSL_PARAM keygen_params[] = {
        OSSL_PARAM_construct_uint(OSSL_PKEY_PARAM_DH_PRIV_LEN, &private_bits),
        OSSL_PARAM_construct_end()
    };
    if (!ctx || EVP_PKEY_keygen_init(ctx) != 1 ||
        EVP_PKEY_CTX_set_params(ctx, keygen_params) != 1 ||
        EVP_PKEY_generate(ctx, &key) != 1 ||
        EVP_PKEY_get_bn_param(key, OSSL_PKEY_PARAM_PUB_KEY, &pub) != 1 ||
        BN_bn2binpad(pub, public_bytes, GROUP_BYTES) != GROUP_BYTES) {
        EVP_PKEY_free(key);
        key = NULL;
    }
    BN_free(pub);
    EVP_PKEY_CTX_free(ctx);
    EVP_PKEY_free(params);
    return key;
}

void rediwm_secret_handshake_destroy(void *key)
{
    EVP_PKEY_free(key);
}

// The caller allocates shared and output on locked pages. The library
// verifies the peer public key (including subgroup) and derives the padded
// shared value. HKDF-SHA256: zero salt, empty info, fixed 16-byte output.
// All failure paths scrub both buffers. No plaintext transfer here.
int rediwm_secret_handshake_derive(void *private_key, const uint8_t *peer,
    size_t peer_size, uint8_t shared[GROUP_BYTES], uint8_t output[KEY_BYTES])
{
    // The protocol names the PKCS#3 p/g group. The separate validation
    // object includes its known prime-order subgroup so the provider also
    // checks subgroup membership (not just the public value range).
    EVP_PKEY *public_key = group_key(peer, peer_size, 0);
    EVP_PKEY *validation_key = group_key(peer, peer_size, 1);
    EVP_PKEY_CTX *check = validation_key ? EVP_PKEY_CTX_new_from_pkey(NULL, validation_key, NULL) : NULL;
    EVP_PKEY_CTX *derive = private_key ? EVP_PKEY_CTX_new_from_pkey(NULL, private_key, NULL) : NULL;
    EVP_KDF *kdf = NULL;
    EVP_KDF_CTX *kdf_ctx = NULL;
    int ok = 0;
    size_t len = GROUP_BYTES;
    uint8_t salt[32] = {0};
    char digest[] = "SHA256";
    char mode[] = "EXTRACT_AND_EXPAND";
    OSSL_PARAM params[] = {
        OSSL_PARAM_construct_utf8_string(OSSL_KDF_PARAM_DIGEST, digest, 0),
        OSSL_PARAM_construct_utf8_string(OSSL_KDF_PARAM_MODE, mode, 0),
        OSSL_PARAM_construct_octet_string(OSSL_KDF_PARAM_KEY, shared, GROUP_BYTES),
        OSSL_PARAM_construct_octet_string(OSSL_KDF_PARAM_SALT, salt, sizeof(salt)),
        OSSL_PARAM_construct_end()
    };
    if (!check || !derive || EVP_PKEY_public_check(check) != 1 ||
        EVP_PKEY_derive_init(derive) != 1 ||
        EVP_PKEY_CTX_set_dh_pad(derive, 1) != 1 ||
        EVP_PKEY_derive_set_peer(derive, public_key) != 1 ||
        EVP_PKEY_derive(derive, shared, &len) != 1 || len != GROUP_BYTES)
        goto done;
    kdf = EVP_KDF_fetch(NULL, "HKDF", NULL);
    kdf_ctx = kdf ? EVP_KDF_CTX_new(kdf) : NULL;
    if (kdf_ctx && EVP_KDF_derive(kdf_ctx, output, KEY_BYTES, params) == 1)
        ok = 1;
done:
    OPENSSL_cleanse(shared, GROUP_BYTES);
    if (!ok)
        OPENSSL_cleanse(output, KEY_BYTES);
    EVP_KDF_CTX_free(kdf_ctx);
    EVP_KDF_free(kdf);
    EVP_PKEY_CTX_free(derive);
    EVP_PKEY_CTX_free(check);
    EVP_PKEY_free(validation_key);
    EVP_PKEY_free(public_key);
    return ok;
}
