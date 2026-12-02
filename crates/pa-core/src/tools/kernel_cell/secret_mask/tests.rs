use super::*;

/// The secrets are put together at run time, so this file holds no string a
/// secret scanner reads as a token.
fn token(prefix: &str, body: &str) -> String {
    format!("{prefix}{body}")
}

fn counts(kinds: &[(SecretKind, u64)]) -> MaskCounts {
    let mut counts = MaskCounts::default();
    for (kind, count) in kinds {
        counts.add(*kind, *count);
    }
    counts
}

/// Each shape is masked as its kind, the credential this process holds
/// exactly; ordinary text that looks a little like one is left alone.
#[test]
fn each_secret_shape_is_masked_and_ordinary_text_is_not() {
    let aws = token("AKIA", "IOSFODNN7EXAMPLE");
    let github = token("ghp_", &"a1B2".repeat(9));
    let fine_grained = token("github_pat_", &"11ABCDEFG0".repeat(3));
    let api_key = token("sk-proj-", "Ab3dEf6hIj9kLm2nOp5q");
    let anthropic = token("sk-ant-api03-", "Ab3dEf6hIj9kLm2nOp5qRs");
    let slack = token("xoxb-", "1234567890-abcdefABCDEF");
    let google = token("AIza", &"Sy0123456789abcdefghijklmnopqrstu-_"[..35]);
    let jwt = token(
        "eyJhbGciOiJIUzI1NiJ9.",
        "eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U",
    );
    let pem = token(
        "-----BEGIN RSA PRIVATE ",
        "KEY-----\nMIIEpAIBAAKCAQEA\nq0xY\n-----END RSA PRIVATE KEY-----",
    );
    let held = "held-credential-value-42".to_string();
    let text = format!(
        "aws {aws}\ngh {github} {fine_grained}\nopenai {api_key}\nanthropic {anthropic}\n\
slack {slack}\ngoogle {google}\nauth: Bearer {jwt}\n{pem}\n\
GITHUB_TOKEN=abc123\nexport AWS_SECRET_ACCESS_KEY=\"wJalr XUtnFEMI\"\ndb_password=hunter2\n\
config uses {held}\n"
    );
    let ordinary = "commit 3f786850e387550fdab836ed7e6dc881de23001b\n\
id 123e4567-e89b-12d3-a456-426614174000\n\
image iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==\n\
Pass the token to the login and keep the password secret.\n\
let token = read_token();\nTOKENIZERS_PARALLELISM=false\nAPI_KEY=$OPENAI_API_KEY\n\
pip install sk-learn-extensions-for-everyone\n";
    let mut found = MaskCounts::default();
    let masked = (mask(&text, std::slice::from_ref(&held), &mut found), found);
    let mut none = MaskCounts::default();
    let untouched = (mask(ordinary, &[held], &mut none), none);
    assert_eq!(
        (masked, untouched),
        (
            (
                Some(
                    "aws [REDACTED:aws]\ngh [REDACTED:github] [REDACTED:github]\n\
openai [REDACTED:api_key]\nanthropic [REDACTED:api_key]\nslack [REDACTED:slack]\n\
google [REDACTED:google]\nauth: Bearer [REDACTED:jwt]\n[REDACTED:private_key]\n\
GITHUB_TOKEN=[REDACTED:env]\nexport AWS_SECRET_ACCESS_KEY=[REDACTED:env]\n\
db_password=[REDACTED:env]\nconfig uses [REDACTED:credential]\n"
                        .to_string()
                ),
                counts(&[
                    (SecretKind::Credential, 1),
                    (SecretKind::PrivateKey, 1),
                    (SecretKind::Aws, 1),
                    (SecretKind::Github, 2),
                    (SecretKind::ApiKey, 2),
                    (SecretKind::Slack, 1),
                    (SecretKind::Google, 1),
                    (SecretKind::Jwt, 1),
                    (SecretKind::Env, 3),
                ]),
            ),
            (None, MaskCounts::default()),
        )
    );
}
