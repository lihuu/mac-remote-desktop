//! Hatch Windows Credential Provider V2 COM DLL (`mrd_credprov.dll`).
//!
//! 工作方式：
//! 1. `LogonUI.exe`（以 `NT AUTHORITY\SYSTEM` 运行在开机登录或锁屏界面）通过 COM 加载本 DLL；
//! 2. `HatchProvider` 在 `Advise()` 后拉起本机命名管道 `\\.\pipe\hatch-credprov`
//!    （ACL 仅放行 `SYSTEM` 且拒绝远程连接）；
//! 3. 平常无人远程登录时 `GetCredentialCount()` 返回 `0`，**不会**在 Windows 锁屏上多出一块多余瓷贴；
//! 4. 当 Mac 端发来 `login` 消息时，`mrd-host --secure-desktop`（同为 `SYSTEM`）或 `mrd-service`
//!    将凭据写入该管道 → `HatchProvider` 收到后触发 `ICredentialProviderEvents::CredentialsChanged`；
//! 5. `LogonUI.exe` 重新枚举，`GetCredentialCount()` 返回 `(1, default=0, autoLogon=TRUE)` →
//!    `LogonUI` 立即调用 `GetSerialization()` 获取 `CredPackAuthenticationBufferW` 打包的 Negotiate 凭据，
//!    并走 Windows 官方 LSA 流程完成开机登录或锁屏解锁；
//! 6. `LogonUI` 回调 `ReportResult(ntstatus, substatus)` 后，结果通过管道同步返回给调用方，
//!    内存里的密码随即清零。

pub mod protocol;

#[cfg(windows)]
mod win_impl;

#[cfg(windows)]
pub use win_impl::{
    DllCanUnloadNow, DllGetClassObject, DllRegisterServer, DllUnregisterServer,
    register_dll_at_path, send_pipe_request, unregister_from_registry,
};
