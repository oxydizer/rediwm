// OpenSSL 3 implementation of the Secret Service legacy AES-CBC framing.
// This is not authenticated encryption. Do not use it for vault storage.
#include <stddef.h>
#include <stdint.h>
#include <openssl/evp.h>
#include <openssl/rand.h>

enum { BLOCK_BYTES = 16, MAX_PLAINTEXT = 65536 };

int rediwm_session_encrypt(const uint8_t key[BLOCK_BYTES],
    const uint8_t *plaintext, size_t length,
    uint8_t iv[BLOCK_BYTES], uint8_t *ciphertext, size_t capacity)
{
    if (length > MAX_PLAINTEXT || capacity != (length / BLOCK_BYTES + 1) * BLOCK_BYTES)
        return 0;
    EVP_CIPHER *cipher = EVP_CIPHER_fetch(NULL, "AES-128-CBC", NULL);
    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    int first = 0, final = 0, ok = 0;
    if (cipher && ctx && RAND_bytes(iv, BLOCK_BYTES) == 1 &&
        EVP_EncryptInit_ex2(ctx, cipher, key, iv, NULL) == 1 &&
        EVP_EncryptUpdate(ctx, ciphertext, &first, plaintext, (int)length) == 1 &&
        first >= 0 && (size_t)first <= capacity - BLOCK_BYTES &&
        EVP_EncryptFinal_ex(ctx, ciphertext + first, &final) == 1 &&
        final > 0 && (size_t)first + (size_t)final == capacity)
        ok = 1;
    EVP_CIPHER_CTX_free(ctx);
    EVP_CIPHER_free(cipher);
    if (!ok) {
        OPENSSL_cleanse(iv, BLOCK_BYTES);
        OPENSSL_cleanse(ciphertext, capacity);
    }
    return ok;
}

// Output storage is owned by the caller and page-locked. The library handles
// padding. No partial output is returned on any failure. The caller must use
// one generic failure for invalid encrypted inputs, not expose padding errors.
int rediwm_session_decrypt(const uint8_t key[BLOCK_BYTES],
    const uint8_t iv[BLOCK_BYTES], const uint8_t *ciphertext, size_t length,
    uint8_t *plaintext, size_t capacity, size_t *written)
{
    *written = 0;
    if (length < BLOCK_BYTES || length > MAX_PLAINTEXT + BLOCK_BYTES ||
        length % BLOCK_BYTES != 0 || capacity != length)
        return 0;
    EVP_CIPHER *cipher = EVP_CIPHER_fetch(NULL, "AES-128-CBC", NULL);
    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    int first = 0, final = 0, ok = 0;
    if (cipher && ctx &&
        EVP_DecryptInit_ex2(ctx, cipher, key, iv, NULL) == 1 &&
        EVP_DecryptUpdate(ctx, plaintext, &first, ciphertext, (int)length) == 1 &&
        first >= 0 && (size_t)first <= capacity - BLOCK_BYTES &&
        EVP_DecryptFinal_ex(ctx, plaintext + first, &final) == 1 &&
        final >= 0 && (size_t)first + (size_t)final <= MAX_PLAINTEXT) {
        *written = (size_t)first + (size_t)final;
        ok = 1;
    }
    EVP_CIPHER_CTX_free(ctx);
    EVP_CIPHER_free(cipher);
    if (!ok)
        OPENSSL_cleanse(plaintext, capacity);
    return ok;
}
