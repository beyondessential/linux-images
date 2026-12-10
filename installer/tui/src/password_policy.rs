use std::io::Write;
use std::process::{Command, Stdio};

use crate::paths;

/// Decides whether a login password may be used: `Err` carries the reason.
pub type PasswordPolicy = fn(&str) -> Result<(), String>;

/// Check a password against the pwquality rules of the live system, which
/// carries the image's rules file, so the installer refuses exactly what the
/// installed system would.
// r[impl installer.password-quality]
pub fn check(password: &str) -> Result<(), String> {
    // pwscore reads a single line, so a password with a line break in it
    // would be checked only up to the break.
    if password.chars().any(char::is_control) {
        return Err("The password must not contain control characters.".into());
    }
    let unavailable = |e: std::io::Error| {
        format!(
            "Cannot check the password: {} failed ({e}).",
            paths::PWSCORE
        )
    };
    let mut child = Command::new(paths::PWSCORE)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(unavailable)?;
    if let Some(mut stdin) = child.stdin.take() {
        writeln!(stdin, "{password}").map_err(unavailable)?;
    }
    let output = child.wait_with_output().map_err(unavailable)?;
    if output.status.success() {
        Ok(())
    } else {
        Err(reason(&String::from_utf8_lossy(&output.stderr)))
    }
}

/// A policy that accepts every password, for tests that are not about it.
pub fn accept_all(_password: &str) -> Result<(), String> {
    Ok(())
}

/// pwscore prints a "Password quality check failed:" header and then the
/// reason; anything before the header (such as a missing dictionary) is
/// detail that the reason line already sums up.
fn reason(stderr: &str) -> String {
    stderr
        .lines()
        .map(str::trim)
        .rfind(|l| !l.is_empty() && !l.starts_with("Password quality check failed"))
        .map(str::to_string)
        .unwrap_or_else(|| "The password does not meet the password rules.".into())
}

#[cfg(test)]
mod tests {
    use std::path::Path;

    use super::*;

    // r[verify installer.password-quality]
    #[test]
    fn reason_is_the_line_after_the_header() {
        let stderr =
            "Password quality check failed:\n The password is shorter than 14 characters\n";
        assert_eq!(reason(stderr), "The password is shorter than 14 characters");
    }

    // r[verify installer.password-quality]
    #[test]
    fn reason_skips_detail_before_the_header() {
        let stderr = "/var/cache/cracklib/cracklib_dict.pwd: No such file or directory\n\
                      Password quality check failed:\n \
                      The password fails the dictionary check - error loading dictionary\n";
        assert_eq!(
            reason(stderr),
            "The password fails the dictionary check - error loading dictionary"
        );
    }

    // r[verify installer.password-quality]
    #[test]
    fn reason_has_a_fallback() {
        assert_eq!(reason(""), "The password does not meet the password rules.");
    }

    // r[verify installer.password-quality]
    #[test]
    fn control_characters_are_refused() {
        assert!(check("orca-passage-story\n8199").is_err());
    }

    // Exercises the real checker where pwquality is installed with the image's
    // rules; elsewhere there is nothing to run it against.
    // r[verify installer.password-quality]
    #[test]
    fn real_checker_where_available() {
        if !Path::new(paths::PWSCORE).exists() {
            eprintln!("skipping: {} not installed", paths::PWSCORE);
            return;
        }
        assert_eq!(check("orca-passage-story-8199"), Ok(()));
        let short = check("pw").unwrap_err();
        assert!(short.contains("shorter"), "unexpected reason: {short}");
    }
}
