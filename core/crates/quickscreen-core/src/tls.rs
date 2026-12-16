use std::ffi::OsString;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use rcgen::{CertificateParams, DnType, KeyPair, PKCS_ECDSA_P256_SHA256};
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{verify_tls12_signature, verify_tls13_signature, WebPkiSupportedAlgorithms};
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, ServerName, UnixTime};
use rustls::{
    ClientConfig, DigitallySignedStruct, Error as RustlsError, ServerConfig, SignatureScheme,
};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;
use thiserror::Error;
use tokio_rustls::{TlsAcceptor, TlsConnector};

pub const QUICKSCREEN_TLS_SERVER_NAME: &str = "quickscreen.local";

#[derive(Debug, Error)]
pub enum TlsError {
    #[error("TLS certificate generation error: {0}")]
    CertGen(String),
    #[error("TLS configuration error: {0}")]
    Config(String),
    #[error("TLS IO error: {0}")]
    Io(#[from] std::io::Error),
    #[error("server certificate fingerprint mismatch: expected {expected}, observed {observed}")]
    FingerprintMismatch { expected: String, observed: String },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeviceTlsIdentity {
    pub cert_der: Vec<u8>,
    pub key_der: Vec<u8>,
    pub cert_pem: String,
    pub key_pem: String,
    pub cert_sha256: String,
}

impl DeviceTlsIdentity {
    pub fn generate() -> Result<Self, TlsError> {
        let key_pair = KeyPair::generate_for(&PKCS_ECDSA_P256_SHA256)
            .map_err(|e| TlsError::CertGen(e.to_string()))?;
        let mut params = CertificateParams::new(vec![QUICKSCREEN_TLS_SERVER_NAME.to_string()])
            .map_err(|e| TlsError::CertGen(e.to_string()))?;
        params
            .distinguished_name
            .push(DnType::CommonName, "QuickScreen Direct Receiver");
        let cert = params
            .self_signed(&key_pair)
            .map_err(|e| TlsError::CertGen(e.to_string()))?;

        let cert_der = cert.der().to_vec();
        let key_der = key_pair.serialize_der();
        let cert_pem = cert.pem();
        let key_pem = key_pair.serialize_pem();
        let cert_sha256 = compute_cert_sha256(&cert_der);

        Ok(Self {
            cert_der,
            key_der,
            cert_pem,
            key_pem,
            cert_sha256,
        })
    }

    pub fn from_pem(cert_pem: &str, key_pem: &str) -> Result<Self, TlsError> {
        let cert_der = CertificateDer::from_pem_slice(cert_pem.as_bytes())
            .map_err(|e| TlsError::Config(format!("invalid cert PEM: {e}")))?
            .to_vec();
        let key_der = PrivateKeyDer::from_pem_slice(key_pem.as_bytes())
            .map_err(|e| TlsError::Config(format!("invalid key PEM: {e}")))?
            .secret_der()
            .to_vec();
        let cert_sha256 = compute_cert_sha256(&cert_der);

        Ok(Self {
            cert_der,
            key_der,
            cert_pem: cert_pem.to_string(),
            key_pem: key_pem.to_string(),
            cert_sha256,
        })
    }

    pub fn load_or_generate(cert_path: &Path, key_path: &Path) -> Result<Self, TlsError> {
        if cert_path.exists() && key_path.exists() {
            let cert_pem = fs::read_to_string(cert_path)?;
            let key_pem = fs::read_to_string(key_path)?;
            if let Ok(identity) = Self::from_pem(&cert_pem, &key_pem) {
                return Ok(identity);
            }
        }

        let identity = Self::generate()?;
        if let Some(parent) = cert_path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)?;
            }
        }
        if let Some(parent) = key_path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)?;
            }
        }

        let cert_tmp = append_tmp_suffix(cert_path);
        let key_tmp = append_tmp_suffix(key_path);
        fs::write(&cert_tmp, &identity.cert_pem)?;
        fs::write(&key_tmp, &identity.key_pem)?;
        fs::rename(&cert_tmp, cert_path)?;
        fs::rename(&key_tmp, key_path)?;

        Ok(identity)
    }
}

fn append_tmp_suffix(path: &Path) -> PathBuf {
    let mut os = OsString::from(path.as_os_str());
    os.push(".tmp");
    PathBuf::from(os)
}

pub fn compute_cert_sha256(cert_der: &[u8]) -> String {
    let digest = Sha256::digest(cert_der);
    hex::encode(digest)
}

pub fn normalize_sha256_hex(input: &str) -> String {
    input
        .trim()
        .chars()
        .filter(|c| *c != ':' && !c.is_whitespace())
        .map(|c| c.to_ascii_lowercase())
        .collect()
}

#[allow(deprecated)]
fn ring_crypto_provider() -> Arc<rustls::crypto::CryptoProvider> {
    Arc::new(rustls::crypto::ring::default_provider())
}

pub fn build_tls_acceptor(identity: &DeviceTlsIdentity) -> Result<TlsAcceptor, TlsError> {
    let provider = ring_crypto_provider();
    let key = PrivateKeyDer::from_pem_slice(identity.key_pem.as_bytes())
        .map_err(|e| TlsError::Config(format!("failed to parse private key: {e}")))?;
    let certs = vec![CertificateDer::from(identity.cert_der.clone())];

    let server_cfg = ServerConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(|e| TlsError::Config(e.to_string()))?
        .with_no_client_auth()
        .with_single_cert(certs, key)
        .map_err(|e| TlsError::Config(e.to_string()))?;

    Ok(TlsAcceptor::from(Arc::new(server_cfg)))
}

#[derive(Debug)]
struct TofuCertVerifier {
    expected_sha256: Option<String>,
    observed_sha256: Arc<Mutex<Option<String>>>,
    algorithms: WebPkiSupportedAlgorithms,
}

impl ServerCertVerifier for TofuCertVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, RustlsError> {
        let observed = compute_cert_sha256(end_entity.as_ref());
        if let Ok(mut guard) = self.observed_sha256.lock() {
            *guard = Some(observed.clone());
        }

        if let Some(expected) = &self.expected_sha256 {
            let expected_norm = normalize_sha256_hex(expected);
            let matches = expected_norm.len() == observed.len()
                && bool::from(expected_norm.as_bytes().ct_eq(observed.as_bytes()));
            if !matches {
                return Err(RustlsError::General(format!(
                    "TOFU certificate fingerprint mismatch: expected {expected_norm}, observed {observed}"
                )));
            }
        }

        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, RustlsError> {
        verify_tls12_signature(message, cert, dss, &self.algorithms)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, RustlsError> {
        verify_tls13_signature(message, cert, dss, &self.algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.algorithms.supported_schemes()
    }
}

pub type ObservedCertSha256 = Arc<Mutex<Option<String>>>;

pub fn build_tls_connector(
    expected_cert_sha256: Option<String>,
) -> Result<(TlsConnector, ObservedCertSha256), TlsError> {
    let provider = ring_crypto_provider();
    let observed = Arc::new(Mutex::new(None));
    let verifier = Arc::new(TofuCertVerifier {
        expected_sha256: expected_cert_sha256.filter(|s| !s.trim().is_empty()),
        observed_sha256: Arc::clone(&observed),
        algorithms: provider.signature_verification_algorithms,
    });

    let client_cfg = ClientConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(|e| TlsError::Config(e.to_string()))?
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_no_client_auth();

    Ok((TlsConnector::from(Arc::new(client_cfg)), observed))
}

pub fn tls_server_name() -> ServerName<'static> {
    ServerName::try_from(QUICKSCREEN_TLS_SERVER_NAME).expect("valid static DNS server name")
}
