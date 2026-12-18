//! PaDesk client for RFC 9807. Only the request and proof objects go over the
//! wire. Never persist the opaque state, password or client export secret.
#![deny(unsafe_op_in_unsafe_fn)]
use argon2::{Algorithm, Argon2, Params, Version};
use base64::{Engine, engine::general_purpose::STANDARD as B64};
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use opaque_ke::{
    ClientLogin, ClientLoginFinishParameters, ClientRegistration,
    ClientRegistrationFinishParameters, CredentialResponse, RegistrationResponse,
    ciphersuite::CipherSuite,
};
use rand_core::OsRng;
use serde::{Deserialize, Serialize};
use sha2::Sha256;
use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

struct Suite;
impl CipherSuite for Suite {
    type OprfCs = opaque_ke::Ristretto255;
    type KeyExchange = opaque_ke::TripleDh<opaque_ke::Ristretto255, sha2::Sha512>;
    type Ksf = Argon2<'static>;
}

#[derive(Default, Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
struct Wire {
    #[serde(skip_serializing_if = "Option::is_none")]
    login: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    registration: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    tag: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    context: Option<String>,
}
#[derive(Deserialize, Zeroize, ZeroizeOnDrop)]
struct Input {
    op: String,
    mode: Option<String>,
    password: String,
    new_password: Option<String>,
    legacy_salt: Option<String>,
    state: Option<String>,
    reply: Option<Wire>,
}
#[derive(Serialize, Zeroize, ZeroizeOnDrop)]
struct Begin {
    state: String,
    request: Wire,
}
#[derive(Serialize, Zeroize, ZeroizeOnDrop)]
struct Finish {
    proof: Wire,
    key: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    old_key: Option<String>,
}
type Result<T> = std::result::Result<T, ()>;

fn decode(value: &str) -> Result<Zeroizing<Vec<u8>>> {
    B64.decode(value).map(Zeroizing::new).map_err(|_| ())
}
fn valid_secret(p: &str) -> bool {
    p.len() <= 1024 && p.chars().count() >= 12
}
fn wrapping_key(export: &[u8]) -> Result<String> {
    let mut out = Zeroizing::new([0u8; 32]);
    Hkdf::<Sha256>::new(None, export)
        .expand(b"padesk/recovery/key/v1", out.as_mut())
        .map_err(|_| ())?;
    Ok(B64.encode(*out))
}
fn begin(input: &Input) -> Result<Vec<u8>> {
    let mode = input.mode.as_deref().ok_or(())?;
    if !matches!(mode, "login" | "register" | "change")
        || (mode == "change") != input.new_password.is_some()
        || (mode != "login" && input.legacy_salt.is_some())
    {
        return Err(());
    }
    let mut wire = Wire::default();
    let mut state = Wire::default();
    if mode != "register" {
        let mut old = Zeroizing::new(input.password.as_bytes().to_vec());
        if let Some(s) = &input.legacy_salt {
            // Exactly the PHC parameters of the previous PaCore version. The
            // verifier stays local. A fresh client-only enrollment replaces it.
            let salt = decode(s)?;
            if salt.len() != 16 {
                return Err(());
            }
            let mut previous = Zeroizing::new(vec![0u8; 32]);
            Argon2::new(
                Algorithm::Argon2id,
                Version::V0x13,
                Params::new(32768, 3, 1, Some(32)).map_err(|_| ())?,
            )
            .hash_password_into(old.as_slice(), &salt, &mut previous)
            .map_err(|_| ())?;
            old = previous;
            state.tag = Some(B64.encode(&*old));
        }
        let login = ClientLogin::<Suite>::start(&mut OsRng, &old).map_err(|_| ())?;
        wire.login = Some(B64.encode(login.message.serialize()));
        state.login = Some(B64.encode(login.state.serialize()));
    }
    if mode != "login" || input.legacy_salt.is_some() {
        let user = input.new_password.as_ref().unwrap_or(&input.password);
        let start =
            ClientRegistration::<Suite>::start(&mut OsRng, user.as_bytes()).map_err(|_| ())?;
        wire.registration = Some(B64.encode(start.message.serialize()));
        state.registration = Some(B64.encode(start.state.serialize()));
    }
    let encoded = Zeroizing::new(serde_json::to_vec(&state).map_err(|_| ())?);
    serde_json::to_vec(&Begin {
        state: B64.encode(&*encoded),
        request: wire,
    })
    .map_err(|_| ())
}
fn finish(input: &Input) -> Result<Vec<u8>> {
    let stored: Wire =
        serde_json::from_slice(&decode(input.state.as_deref().ok_or(())?)?).map_err(|_| ())?;
    let reply = input.reply.as_ref().ok_or(())?;
    if stored.login.is_some() != reply.login.is_some()
        || stored.registration.is_some() != reply.registration.is_some()
        || (stored.login.is_some() && stored.registration.is_some() && stored.tag.is_none())
            != input.new_password.is_some()
    {
        return Err(());
    }
    let mut proof = Wire::default();
    let mut old_key = None;
    let mut session = None;
    if let (Some(s), Some(r)) = (&stored.login, &reply.login) {
        let login = ClientLogin::<Suite>::deserialize(&decode(s)?).map_err(|_| ())?;
        let response = CredentialResponse::deserialize(&decode(r)?).map_err(|_| ())?;
        let p = match &stored.tag {
            Some(value) => decode(value)?,
            None => Zeroizing::new(input.password.as_bytes().to_vec()),
        };
        let context = decode(reply.context.as_deref().ok_or(())?)?;
        if context.len() != 32 {
            return Err(());
        }
        let mut result = login
            .finish(
                &mut OsRng,
                &p,
                response,
                ClientLoginFinishParameters {
                    context: Some(&context),
                    ..Default::default()
                },
            )
            .map_err(|_| ())?;
        old_key = Some(wrapping_key(&result.export_key)?);
        proof.login = Some(B64.encode(result.message.serialize()));
        session = Some(Zeroizing::new(result.session_key.to_vec()));
        result.export_key.zeroize();
        result.session_key.zeroize();
    }
    let key = if let (Some(s), Some(r)) = (&stored.registration, &reply.registration) {
        let registration = ClientRegistration::<Suite>::deserialize(&decode(s)?).map_err(|_| ())?;
        let response = RegistrationResponse::deserialize(&decode(r)?).map_err(|_| ())?;
        let p = input.new_password.as_ref().unwrap_or(&input.password);
        let mut result = registration
            .finish(
                &mut OsRng,
                p.as_bytes(),
                response,
                ClientRegistrationFinishParameters::default(),
            )
            .map_err(|_| ())?;
        let upload = result.message.serialize();
        if let Some(session) = session {
            let mut mac = Hmac::<Sha256>::new_from_slice(&session).map_err(|_| ())?;
            mac.update(b"PaDesk registration v1");
            mac.update(&upload);
            proof.tag = Some(B64.encode(mac.finalize().into_bytes()));
        }
        proof.registration = Some(B64.encode(upload));
        let key = wrapping_key(&result.export_key)?;
        result.export_key.zeroize();
        key
    } else {
        old_key.take().ok_or(())?
    };
    if stored.tag.is_some() {
        old_key.zeroize();
    }
    serde_json::to_vec(&Finish {
        proof,
        key,
        old_key,
    })
    .map_err(|_| ())
}
/// Process a single request, returning sensitive UTF8 JSON to the caller.
pub fn run(input: &[u8]) -> Option<Zeroizing<Vec<u8>>> {
    if input.is_empty() || input.len() > 16384 {
        return None;
    }
    let input: Input = serde_json::from_slice(input).ok()?;
    if !valid_secret(&input.password)
        || input
            .new_password
            .as_ref()
            .is_some_and(|p| !valid_secret(p))
    {
        return None;
    }
    let out = match input.op.as_str() {
        "begin" => begin(&input),
        "finish" => finish(&input),
        _ => return None,
    };
    out.map(Zeroizing::new).ok()
}
/// # Safety
/// Input and output must point to valid, non-overlapping buffers of the
/// supplied sizes. No pointers are retained. Wipe the buffers after use.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn padesk_account_run(
    input: *const u8,
    len: usize,
    output: *mut u8,
    cap: usize,
) -> i32 {
    if input.is_null() || output.is_null() || !(1..=16384).contains(&len) {
        return -1;
    }
    let Some(result) = run(unsafe { std::slice::from_raw_parts(input, len) }) else {
        return -2;
    };
    if result.len() > cap {
        return -3;
    }
    unsafe { std::ptr::copy_nonoverlapping(result.as_ptr(), output, result.len()) }
    result.len() as i32
}
#[cfg(target_arch = "wasm32")]
mod browser {
    use zeroize::Zeroize;
    #[link(wasm_import_module = "env")]
    unsafe extern "C" {
        fn padesk_random(dst: *mut u8, len: usize) -> i32;
    }
    fn random(out: &mut [u8]) -> Result<(), getrandom::Error> {
        if unsafe { padesk_random(out.as_mut_ptr(), out.len()) } == 0 {
            Ok(())
        } else {
            Err(getrandom::Error::UNSUPPORTED)
        }
    }
    getrandom::register_custom_getrandom!(random);
    #[unsafe(no_mangle)]
    pub extern "C" fn padesk_allocate() -> *mut u8 {
        Box::into_raw(Box::new([0u8; 32768])).cast()
    }
    /// # Safety
    /// Pointer returned once by padesk_allocate, not yet released.
    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn padesk_release(buf: *mut u8) {
        if !buf.is_null() {
            let mut b = unsafe { Box::from_raw(buf.cast::<[u8; 32768]>()) };
            b.zeroize()
        }
    }
}
