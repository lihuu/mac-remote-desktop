//! `mrd-credprov` 与 `mrd-host` / `mrd-service` 之间的本机命名管道协议与纯逻辑辅助函数。
//!
//! 本模块不依赖任何 Windows API，可在 macOS / Linux 上直接运行单元测试。

use serde::{Deserialize, Serialize};
use zeroize::Zeroize;

/// Hatch Credential Provider 的固定 COM CLSID。
/// 注册表路径：
/// - `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Authentication\Credential Providers\{7B91E4A2-5D3C-4F81-9E2A-4C8B1D6F30A1}`
/// - `HKLM\SOFTWARE\Classes\CLSID\{7B91E4A2-5D3C-4F81-9E2A-4C8B1D6F30A1}`
pub const CREDPROV_CLSID_STR: &str = "{7B91E4A2-5D3C-4F81-9E2A-4C8B1D6F30A1}";
pub const CREDPROV_FRIENDLY_NAME: &str = "Hatch Credential Provider";

/// SYSTEM 专用命名管道（仅允许 `NT AUTHORITY\SYSTEM` 本机连接）。
pub const CREDPROV_PIPE_NAME: &str = r"\\.\pipe\hatch-credprov";

/// 管道请求（行分隔 JSON，以 `\n` 结尾）。
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "cmd")]
pub enum PipeRequest {
    /// 探活：验证 `LogonUI.exe` 已加载 DLL 且管道可连通。
    Ping,
    /// 提交远程登录凭据，触发 Credential Provider 自动登录 / 解锁。
    Logon {
        user: String,
        password: String,
        #[serde(default)]
        domain: Option<String>,
    },
}

impl Drop for PipeRequest {
    fn drop(&mut self) {
        if let PipeRequest::Logon {
            user,
            password,
            domain,
        } = self
        {
            user.zeroize();
            password.zeroize();
            if let Some(d) = domain {
                d.zeroize();
            }
        }
    }
}

/// 管道应答（行分隔 JSON，以 `\n` 结尾）。
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PipeResponse {
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ntstatus: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
}

impl PipeResponse {
    pub fn ok(detail: Option<String>) -> Self {
        Self {
            ok: true,
            error: None,
            ntstatus: None,
            detail,
        }
    }

    pub fn err(message: impl Into<String>, ntstatus: Option<u32>) -> Self {
        Self {
            ok: false,
            error: Some(message.into()),
            ntstatus,
            detail: None,
        }
    }
}

/// 组装传给 `CredPackAuthenticationBufferW` 的完整用户名。
///
/// 规则：
/// - 显式给了非空 `domain` 且 `user` 不含 `\` / `@` → `"{domain}\\{user}"`；
/// - `user` 本身已经带 `\`（如 `DOMAIN\alice`、`.\alice`）或 `@`（如微软账号 `alice@outlook.com`）→ 原样返回；
/// - 否则若有本机 NetBIOS 计算机名 → `"{computer}\\{user}"`，无计算机名时回退 `".\\{user}"`。
pub fn format_logon_username(user: &str, domain: Option<&str>, computer_name: Option<&str>) -> String {
    let user = user.trim();
    if user.is_empty() {
        return String::new();
    }
    if user.contains('\\') || user.contains('@') {
        return user.to_string();
    }
    if let Some(dom) = domain.map(str::trim).filter(|s| !s.is_empty()) {
        return format!("{dom}\\{user}");
    }
    if let Some(host) = computer_name.map(str::trim).filter(|s| !s.is_empty()) {
        return format!("{host}\\{user}");
    }
    format!(".\\{user}")
}

/// 从带域或 UPN 的账号名里提取纯用户名，用于匹配 `ICredentialProviderUserArray` 中的条目。
pub fn normalize_account_match_key(raw: &str) -> String {
    let trimmed = raw.trim();
    if let Some((_, name)) = trimmed.rsplit_once('\\') {
        return name.trim().to_ascii_lowercase();
    }
    trimmed.to_ascii_lowercase()
}

/// 将 LSA `ReportResult` 的 `NTSTATUS` 翻译为人类可读的中文提示。
pub fn describe_ntstatus(status: i32, substatus: i32) -> String {
    let code = status as u32;
    let sub = substatus as u32;
    let effective = if code == 0xC000_006D && sub != 0 {
        sub
    } else {
        code
    };
    let text = match effective {
        0x0000_0000 => "登录成功",
        0xC000_006A => "密码不正确",
        0xC000_0064 => "账号不存在",
        0xC000_006D => "用户名或密码不正确",
        0xC000_006E => "账号受策略限制，无法登录",
        0xC000_006F => "当前时间段不允许登录",
        0xC000_0070 => "此工作站不允许该账号登录",
        0xC000_0071 => "密码已过期，请先在本机修改密码",
        0xC000_0072 => "账号已被禁用",
        0xC000_0193 => "账号已过期",
        0xC000_0224 => "首次登录必须更改密码",
        0xC000_0234 => "账号已被锁定（多次输错密码），请稍后再试",
        0xC000_005E => "没有可用的登录服务器验证该域账号",
        _ => "Windows 拒绝登录",
    };
    if sub != 0 && sub != code {
        format!("{text}（status=0x{code:08X}, substatus=0x{sub:08X}）")
    } else {
        format!("{text}（0x{code:08X}）")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn format_username_prefers_explicit_domain_then_computer_then_dot() {
        assert_eq!(
            format_logon_username("lihu", Some("CORP"), Some("WIN11")),
            "CORP\\lihu"
        );
        assert_eq!(
            format_logon_username("lihu", None, Some("WIN11")),
            "WIN11\\lihu"
        );
        assert_eq!(format_logon_username("lihu", Some("  "), None), ".\\lihu");
        assert_eq!(
            format_logon_username("user@outlook.com", Some("IGNORED"), Some("WIN11")),
            "user@outlook.com"
        );
        assert_eq!(
            format_logon_username("DOMAIN\\alice", Some("OTHER"), Some("WIN11")),
            "DOMAIN\\alice"
        );
    }

    #[test]
    fn normalize_match_key_strips_domain_and_lowercases() {
        assert_eq!(normalize_account_match_key("WIN11\\LiHu"), "lihu");
        assert_eq!(normalize_account_match_key(".\\Admin"), "admin");
        assert_eq!(
            normalize_account_match_key("LiHu@Outlook.com"),
            "lihu@outlook.com"
        );
    }

    #[test]
    fn describe_ntstatus_uses_substatus_for_logon_failure() {
        let msg = describe_ntstatus(0xC000_006Du32 as i32, 0xC000_006Au32 as i32);
        assert!(msg.contains("密码不正确"));
        assert!(msg.contains("0xC000006A"));

        let locked = describe_ntstatus(0xC000_0234u32 as i32, 0);
        assert!(locked.contains("账号已被锁定"));
    }

    #[test]
    fn pipe_json_roundtrip() {
        let req = PipeRequest::Logon {
            user: "lihu".into(),
            password: "secret".into(),
            domain: None,
        };
        let line = serde_json::to_string(&req).unwrap();
        let parsed: PipeRequest = serde_json::from_str(&line).unwrap();
        match &parsed {
            PipeRequest::Logon {
                user,
                password,
                domain,
            } => {
                assert_eq!(user, "lihu");
                assert_eq!(password, "secret");
                assert_eq!(domain, &None);
            }
            _ => panic!("expected Logon"),
        }

        let resp = PipeResponse::ok(Some("pong".into()));
        let resp_json = serde_json::to_string(&resp).unwrap();
        let resp_back: PipeResponse = serde_json::from_str(&resp_json).unwrap();
        assert_eq!(resp, resp_back);
    }
}
