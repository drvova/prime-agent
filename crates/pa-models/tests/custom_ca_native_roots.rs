// SSL_CERT_FILE is honored by the native loader on Unix. Windows uses the
// system keystore; this fixture must never modify a real keystore.
#![cfg(target_family = "unix")]

mod common;

#[tokio::test]
async fn ssl_cert_file_backs_the_unix_native_catalog_loader() {
    common::fetch_trusting_test_ca("SSL_CERT_FILE").await;
}
