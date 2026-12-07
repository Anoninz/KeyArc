use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

pub const LIMIT: usize = 65_536;

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub v: u32,
    pub id: String,
    pub cmd: String,
    pub args: Args,
}

#[derive(Clone, Debug, Default, Deserialize, PartialEq, Eq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Args {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target: Option<String>,
}

impl Request {
    pub fn validate(&self) -> Result<(), u8> {
        if self.v != 1 {
            return Err(8);
        }
        if self.id.is_empty() || self.id.len() > 96 || self.id.chars().any(char::is_control) {
            return Err(2);
        }
        match self.cmd.as_str() {
            "switch" | "pair"
                if self
                    .args
                    .target
                    .as_ref()
                    .is_some_and(|t| !t.is_empty() && t.len() <= 512) =>
            {
                Ok(())
            }
            "return" | "status" | "devices" | "enable" | "disable" | "doctor"
                if self.args.target.is_none() =>
            {
                Ok(())
            }
            _ => Err(2),
        }
    }

    pub fn parse(line: &[u8]) -> Result<Self, u8> {
        if line.len() > LIMIT
            || line.last() != Some(&b'\n')
            || line[..line.len() - 1].contains(&b'\n')
        {
            return Err(2);
        }
        serde_json::from_slice(line).map_err(|_| 2)
    }

    pub fn response(&self, exit: u8, data: Value) -> Value {
        if exit == 0 {
            json!({"v": 1, "id": self.id, "ok": true, "data": data})
        } else {
            let errors = [
                ("OK", "Success"),
                ("INTERNAL", "Internal or storage error"),
                ("INVALID_ARGUMENT", "Invalid or ambiguous target"),
                ("NOT_RUNNING", "KeyArc is not running or IPC is unavailable"),
                ("UNAUTHORIZED", "Device not authorized"),
                ("PEER_OFFLINE", "Peer offline, busy or unreachable"),
                ("TIMEOUT", "Request timed out"),
                ("PLATFORM_UNAVAILABLE", "Platform or sharing is unavailable"),
                ("IPC_VERSION", "Incompatible IPC version"),
            ];
            let (code, message) = errors[usize::from(exit)];
            json!({"v": 1, "id": self.id, "ok": false, "data": data, "error": {"code": code, "message": message, "exitCode": exit}})
        }
    }
}

pub fn outcome_exit(outcome: keyarc_core::session::Outcome) -> u8 {
    use keyarc_core::session::Outcome::*;
    match outcome {
        Ok => 0,
        Storage => 1,
        Invalid => 2,
        Unauthorized | PinChanged => 4,
        Busy | Offline | Transport => 5,
        TimedOut | Cancelled => 6,
        Platform => 7,
    }
}

pub fn line(value: &impl Serialize) -> Option<Vec<u8>> {
    let mut bytes = serde_json::to_vec(value).ok()?;
    if bytes.len() >= LIMIT {
        return None;
    }
    bytes.push(b'\n');
    Some(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn envelope_is_bounded_versioned_and_only_accepts_public_commands() {
        let valid = b"{\"v\":1,\"id\":\"one\",\"cmd\":\"pair\",\"args\":{\"target\":\"[fe80::1%7]:47823\"}}\n";
        let request = Request::parse(valid).unwrap();
        assert_eq!(request.validate(), Ok(()));
        assert!(Request::parse(&valid[..valid.len() - 1]).is_err());
        assert!(Request::parse(&[valid.as_slice(), valid.as_slice()].concat()).is_err());
        assert!(Request::parse(&vec![b' '; LIMIT + 1]).is_err());
        let mut unsupported = request.clone();
        unsupported.cmd = "approve".into();
        assert_eq!(unsupported.validate(), Err(2));
        unsupported.v = 2;
        assert_eq!(unsupported.validate(), Err(8));
        for code in 0..=8 {
            let result = request.response(code, json!({}));
            assert_eq!(result["ok"], code == 0);
            assert_eq!(line(&result).unwrap().last(), Some(&b'\n'));
        }
    }
}
