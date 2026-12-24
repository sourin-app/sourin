//! Compatibility helpers for protocols that require CBC, RSA, or gzip framing.
use crate::csp::shared::{b64_decode, b64_encode};
use cbc::cipher::{block_padding::Pkcs7, BlockDecryptMut, BlockEncryptMut, KeyIvInit};
use flate2::{read::GzDecoder, write::GzEncoder, Compression};
use rquickjs::{Ctx, Error, Function, Object, Result};
use rsa::{
    pkcs1::DecodeRsaPublicKey, pkcs8::DecodePublicKey, rand_core::OsRng, Pkcs1v15Encrypt,
    RsaPublicKey,
};
use serde::Deserialize;
use std::io::{Read, Write};

const MAX_CRYPTO_BYTES: usize = 4 * 1024 * 1024;
const MAX_GZIP_DECOMPRESS_BYTES: usize = 16 * 1024 * 1024;

fn invalid() -> Error {
    Error::new_from_js_message("string", "UtilError", "加密或压缩参数与数据无效")
}

fn decode_bytes(input: &str, format: &str) -> Result<Vec<u8>> {
    match format {
        "utf8" => Ok(input.as_bytes().to_vec()),
        "base64" => b64_decode(input).map_err(|_| invalid()),
        "hex" if input.is_ascii() && input.len() % 2 == 0 => (0..input.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&input[i..i + 2], 16).map_err(|_| invalid()))
            .collect(),
        _ => Err(invalid()),
    }
}

fn encode_bytes(data: &[u8], format: &str) -> Result<String> {
    match format {
        "utf8" => String::from_utf8(data.to_vec()).map_err(|_| invalid()),
        "base64" => Ok(b64_encode(data)),
        "hex" => Ok(data.iter().map(|b| format!("{b:02x}")).collect()),
        _ => Err(invalid()),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AesOpts {
    #[serde(default = "default_utf8")]
    key_encoding: String,
    #[serde(default = "default_utf8")]
    iv_encoding: String,
    #[serde(default)]
    encoding: Option<String>,
    #[serde(default)]
    input_encoding: Option<String>,
    #[serde(default)]
    output_encoding: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RsaOpts {
    #[serde(default = "default_utf8")]
    input_encoding: String,
    #[serde(default = "default_base64")]
    output_encoding: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GzipCompressOpts {
    #[serde(default = "default_utf8")]
    input_encoding: String,
    #[serde(default = "default_base64")]
    output_encoding: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GzipDecompressOpts {
    #[serde(default = "default_base64")]
    input_encoding: String,
    #[serde(default = "default_utf8")]
    output_encoding: String,
}

fn default_utf8() -> String {
    "utf8".into()
}

fn default_base64() -> String {
    "base64".into()
}

fn aes(
    decrypt: bool,
    input: String,
    key: String,
    iv: String,
    opts_json: String,
) -> Result<String> {
    if input.len() > MAX_CRYPTO_BYTES * 2 || key.len() > 128 || iv.len() > 128 {
        return Err(invalid());
    }
    let opts: AesOpts = serde_json::from_str(&opts_json).map_err(|_| invalid())?;
    let key_bytes = decode_bytes(&key, &opts.key_encoding)?;
    let iv_bytes = decode_bytes(&iv, &opts.iv_encoding)?;
    if iv_bytes.len() != 16 {
        return Err(invalid());
    }

    let legacy_fmt = opts.encoding.as_deref().unwrap_or("base64");
    let input_fmt = if decrypt {
        opts.input_encoding.as_deref().unwrap_or(legacy_fmt)
    } else {
        opts.input_encoding.as_deref().unwrap_or("utf8")
    };
    let output_fmt = if decrypt {
        opts.output_encoding.as_deref().unwrap_or("utf8")
    } else {
        opts.output_encoding.as_deref().unwrap_or(legacy_fmt)
    };

    if decrypt {
        if !matches!(input_fmt, "base64" | "hex")
            || !matches!(output_fmt, "utf8" | "base64" | "hex")
        {
            return Err(invalid());
        }
    } else if !matches!(input_fmt, "utf8" | "base64" | "hex")
        || !matches!(output_fmt, "base64" | "hex")
    {
        return Err(invalid());
    }

    let mut data = decode_bytes(&input, input_fmt)?;
    if data.len() > MAX_CRYPTO_BYTES {
        return Err(invalid());
    }

    macro_rules! run {
        ($algo:ty) => {{
            if decrypt {
                let clear = cbc::Decryptor::<$algo>::new_from_slices(&key_bytes, &iv_bytes)
                    .map_err(|_| invalid())?
                    .decrypt_padded_mut::<Pkcs7>(&mut data)
                    .map_err(|_| invalid())?;
                encode_bytes(clear, output_fmt)
            } else {
                let len = data.len();
                data.resize(len + 16, 0);
                let cipher = cbc::Encryptor::<$algo>::new_from_slices(&key_bytes, &iv_bytes)
                    .map_err(|_| invalid())?
                    .encrypt_padded_mut::<Pkcs7>(&mut data, len)
                    .map_err(|_| invalid())?;
                encode_bytes(cipher, output_fmt)
            }
        }};
    }

    match key_bytes.len() {
        16 => run!(aes::Aes128),
        24 => run!(aes::Aes192),
        32 => run!(aes::Aes256),
        _ => Err(invalid()),
    }
}

fn rsa_encrypt(input: String, pem: String, opts_json: String) -> Result<String> {
    if pem.len() > 8192 || input.len() > 2048 {
        return Err(invalid());
    }
    let opts: RsaOpts = serde_json::from_str(&opts_json).map_err(|_| invalid())?;
    if !matches!(opts.input_encoding.as_str(), "utf8" | "base64" | "hex")
        || !matches!(opts.output_encoding.as_str(), "base64" | "hex")
    {
        return Err(invalid());
    }
    let plain = decode_bytes(&input, &opts.input_encoding)?;
    if plain.len() > 512 {
        return Err(invalid());
    }
    let public = RsaPublicKey::from_public_key_pem(&pem)
        .or_else(|_| RsaPublicKey::from_pkcs1_pem(&pem))
        .map_err(|_| invalid())?;
    let ciphertext = public
        .encrypt(&mut OsRng, Pkcs1v15Encrypt, &plain)
        .map_err(|_| invalid())?;
    encode_bytes(&ciphertext, &opts.output_encoding)
}

fn gzip_compress(input: String, opts_json: String) -> Result<String> {
    if input.len() > MAX_CRYPTO_BYTES * 2 {
        return Err(invalid());
    }
    let opts: GzipCompressOpts = serde_json::from_str(&opts_json).map_err(|_| invalid())?;
    if !matches!(opts.input_encoding.as_str(), "utf8" | "base64" | "hex")
        || !matches!(opts.output_encoding.as_str(), "base64" | "hex")
    {
        return Err(invalid());
    }
    let raw = decode_bytes(&input, &opts.input_encoding)?;
    if raw.len() > MAX_CRYPTO_BYTES {
        return Err(invalid());
    }
    let mut encoder = GzEncoder::new(Vec::new(), Compression::default());
    encoder.write_all(&raw).map_err(|_| invalid())?;
    let compressed = encoder.finish().map_err(|_| invalid())?;
    encode_bytes(&compressed, &opts.output_encoding)
}

fn gzip_decompress(input: String, opts_json: String) -> Result<String> {
    if input.len() > MAX_CRYPTO_BYTES * 2 {
        return Err(invalid());
    }
    let opts: GzipDecompressOpts = serde_json::from_str(&opts_json).map_err(|_| invalid())?;
    if !matches!(opts.input_encoding.as_str(), "base64" | "hex")
        || !matches!(opts.output_encoding.as_str(), "utf8" | "base64" | "hex")
    {
        return Err(invalid());
    }
    let compressed = decode_bytes(&input, &opts.input_encoding)?;
    if compressed.len() > MAX_CRYPTO_BYTES {
        return Err(invalid());
    }
    let decoder = GzDecoder::new(&compressed[..]);
    let mut limited = decoder.take((MAX_GZIP_DECOMPRESS_BYTES + 1) as u64);
    let mut out = Vec::new();
    limited.read_to_end(&mut out).map_err(|_| invalid())?;
    if out.len() > MAX_GZIP_DECOMPRESS_BYTES {
        return Err(Error::new_from_js_message(
            "string",
            "UtilError",
            "gzip 解压结果超过大小上限",
        ));
    }
    encode_bytes(&out, &opts.output_encoding)
}

pub(super) fn bind<'js>(ctx: &Ctx<'js>, util: &Object<'js>) -> Result<()> {
    util.set("aes", Function::new(ctx.clone(), aes)?)?;
    util.set("rsaEncrypt", Function::new(ctx.clone(), rsa_encrypt)?)?;
    util.set("gzipCompress", Function::new(ctx.clone(), gzip_compress)?)?;
    util.set("gzipDecompress", Function::new(ctx.clone(), gzip_decompress)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use super::super::JsPluginProvider;
    use rsa::{
        pkcs8::{EncodePublicKey, LineEnding},
        RsaPrivateKey,
    };

    #[tokio::test]
    async fn host_cipher_vectors_and_bad_inputs() {
        let p = JsPluginProvider::from_source("/** @id cipher @name Cipher */ globalThis.plugin={}")
            .unwrap();
        for (key, expected) in [
            ("00000000000000000000000000000000", "66e94bd4ef8a2c3b884cfa59ca342b2e"),
            (
                "000000000000000000000000000000000000000000000000",
                "aae06992acbf52a3e8f4a96ec9300bd7",
            ),
            (
                "0000000000000000000000000000000000000000000000000000000000000000",
                "dc95c078a2408989ad48a21492842087",
            ),
        ] {
            let value = p
                .call_js(&format!(
                    r#"(() => {{
                const opts={{keyEncoding:'hex',ivEncoding:'hex',encoding:'hex'}};
                const key='{key}', iv='00'.repeat(16), text='\x00'.repeat(16)+'中文';
                const enc=host.util.aesCbcEncrypt(text,key,iv,opts);
                return [enc.slice(0,32),host.util.aesCbcDecrypt(enc,key,iv,opts)===text];
            }})()"#
                ))
                .await
                .unwrap();
            assert_eq!(
                serde_json::from_str::<serde_json::Value>(&value).unwrap(),
                serde_json::json!([expected, true])
            );
        }
        assert_eq!(
            p.call_js("(() => {const k='a'.repeat(16);return host.util.aesCbcDecrypt(host.util.aesCbcEncrypt('abc',k,k),k,k)})()")
                .await
                .unwrap(),
            r#""abc""#
        );
        for expr in [
            "host.util.aesCbcEncrypt('test','bad','0123456789abcdef')",
            "host.util.aesCbcDecrypt('bad','0123456789abcdef','bad')",
            "host.util.rsaEncrypt('test','bad')",
        ] {
            assert!(p.call_js(expr).await.is_err());
        }
    }

    #[tokio::test]
    async fn host_binary_aes_rsa_and_gzip_roundtrip() {
        let private = RsaPrivateKey::new(&mut OsRng, 2048).unwrap();
        let pem = private
            .to_public_key()
            .to_public_key_pem(LineEnding::LF)
            .unwrap();
        let pem_json = serde_json::to_string(&pem).unwrap();

        let p = JsPluginProvider::from_source(
            "/** @id bin-util @name Bin Util */ globalThis.plugin={}",
        )
        .unwrap();

        // 非 UTF-8 原始字节：0x00, 0xff, 0x80, 0xfe, 0x1f, 0x8b
        let expr = format!(
            r#"(() => {{
              const rawHex = '00ff80fe1f8b';
              const rawB64 = 'AP+A/h+L';
              const keyB64 = 'MTIzNDU2Nzg5MDEyMzQ1Ng==';
              const ivB64 = 'YWJjZGVmZ2hpamtsbW5vcA==';
              const aesHex = host.util.aesCbcEncrypt(rawB64, keyB64, ivB64, {{
                keyEncoding: 'base64',
                ivEncoding: 'base64',
                inputEncoding: 'base64',
                outputEncoding: 'hex',
              }});
              const aesDecHex = host.util.aesCbcDecrypt(aesHex, keyB64, ivB64, {{
                keyEncoding: 'base64',
                ivEncoding: 'base64',
                inputEncoding: 'hex',
                outputEncoding: 'hex',
              }});
              const rsaHex = host.util.rsaEncrypt(rawHex, {pem_json}, {{
                inputEncoding: 'hex',
                outputEncoding: 'hex',
              }});
              const gzB64 = host.util.gzipCompress(rawHex, {{
                inputEncoding: 'hex',
                outputEncoding: 'base64',
              }});
              const ungzHex = host.util.gzipDecompress(gzB64, {{
                inputEncoding: 'base64',
                outputEncoding: 'hex',
              }});
              const gzText = host.util.gzipCompress('你好，二进制安全 gzip！');
              const ungzText = host.util.gzipDecompress(gzText);
              return {{ aesDecHex, rsaHex, ungzHex, ungzText }};
            }})()"#
        );

        let res = p.call_js(&expr).await.unwrap();
        let v: serde_json::Value = serde_json::from_str(&res).unwrap();
        assert_eq!(v["aes_dec_hex"], "00ff80fe1f8b");
        assert_eq!(v["ungz_hex"], "00ff80fe1f8b");
        assert_eq!(v["ungz_text"], "你好，二进制安全 gzip！");

        let rsa_cipher = decode_bytes(v["rsa_hex"].as_str().unwrap(), "hex").unwrap();
        assert_eq!(
            private.decrypt(Pkcs1v15Encrypt, &rsa_cipher).unwrap(),
            vec![0x00, 0xff, 0x80, 0xfe, 0x1f, 0x8b]
        );

        // 非法 gzip 数据报错
        assert!(p
            .call_js("host.util.gzipDecompress('YWJjZA==')")
            .await
            .is_err());
    }

    #[test]
    fn rsa_public_key_interoperates() {
        let private = RsaPrivateKey::new(&mut OsRng, 2048).unwrap();
        let pem = private
            .to_public_key()
            .to_public_key_pem(LineEnding::LF)
            .unwrap();
        let encrypted =
            b64_decode(&rsa_encrypt("payload".into(), pem, "{}".into()).unwrap()).unwrap();
        assert_eq!(
            private.decrypt(Pkcs1v15Encrypt, &encrypted).unwrap(),
            b"payload"
        );
    }

    #[test]
    fn gzip_decompress_enforces_size_limit() {
        // 压缩 17 MiB 全零数据（压缩后很小，但解压超 16 MiB 上限）
        let mut encoder = GzEncoder::new(Vec::new(), Compression::fast());
        let chunk = vec![0u8; 1024 * 1024];
        for _ in 0..17 {
            encoder.write_all(&chunk).unwrap();
        }
        let bomb = b64_encode(&encoder.finish().unwrap());
        assert!(gzip_decompress(bomb, r#"{"outputEncoding":"base64"}"#.into()).is_err());
    }
}
