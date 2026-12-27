use std::ffi::c_void;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::mem::size_of;
use std::path::PathBuf;
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicIsize, AtomicU32, Ordering};
use std::sync::mpsc::{self, SyncSender};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use windows::Win32::Foundation::{
    CLASS_E_CLASSNOTAVAILABLE, CLASS_E_NOAGGREGATION, CloseHandle, E_INVALIDARG, E_NOTIMPL,
    E_OUTOFMEMORY, E_POINTER, ERROR_BROKEN_PIPE, ERROR_INSUFFICIENT_BUFFER, ERROR_PIPE_CONNECTED,
    GetLastError, HANDLE, HLOCAL, HMODULE, LocalFree, NTSTATUS, PROPERTYKEY, S_FALSE, S_OK,
};
use windows::Win32::Graphics::Gdi::HBITMAP;
use windows::Win32::Security::Authentication::Identity::{
    LSA_STRING, LsaConnectUntrusted, LsaDeregisterLogonProcess, LsaLookupAuthenticationPackage,
};
use windows::Win32::Security::Authorization::{
    ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1,
};
use windows::Win32::Security::Credentials::{CRED_PACK_FLAGS, CredPackAuthenticationBufferW};
use windows::Win32::Security::{
    LookupAccountNameW, PSECURITY_DESCRIPTOR, PSID, SECURITY_ATTRIBUTES, SID_NAME_USE,
};
use windows::Win32::Storage::FileSystem::{
    CreateFileW, FILE_GENERIC_READ, FILE_GENERIC_WRITE, FILE_SHARE_NONE, OPEN_EXISTING,
    PIPE_ACCESS_DUPLEX, ReadFile, WriteFile,
};
use windows::Win32::System::Com::{
    CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx, CoTaskMemAlloc,
    CoUninitialize, IClassFactory, IClassFactory_Impl, IGlobalInterfaceTable,
};
use windows::Win32::System::LibraryLoader::GetModuleFileNameW;
use windows::Win32::System::Pipes::{
    ConnectNamedPipe, CreateNamedPipeW, DisconnectNamedPipe, PIPE_READMODE_MESSAGE,
    PIPE_REJECT_REMOTE_CLIENTS, PIPE_TYPE_MESSAGE, PIPE_UNLIMITED_INSTANCES, PIPE_WAIT,
    SetNamedPipeHandleState, WaitNamedPipeW,
};
use windows::Win32::System::Registry::{
    HKEY, HKEY_LOCAL_MACHINE, KEY_WRITE, REG_OPTION_NON_VOLATILE, REG_SZ, RegCloseKey,
    RegCreateKeyExW, RegDeleteTreeW, RegSetValueExW,
};
use windows::Win32::System::SystemInformation::{ComputerNameNetBIOS, GetComputerNameExW};
use windows::Win32::UI::Shell::{
    CPFIS_NONE, CPFS_DISPLAY_IN_SELECTED_TILE, CPFT_SMALL_TEXT, CPGSR_NO_CREDENTIAL_NOT_FINISHED,
    CPGSR_RETURN_CREDENTIAL_FINISHED, CPSI_NONE, CPUS_LOGON, CPUS_UNLOCK_WORKSTATION,
    CREDENTIAL_PROVIDER_CREDENTIAL_SERIALIZATION, CREDENTIAL_PROVIDER_FIELD_DESCRIPTOR,
    CREDENTIAL_PROVIDER_FIELD_INTERACTIVE_STATE, CREDENTIAL_PROVIDER_FIELD_STATE,
    CREDENTIAL_PROVIDER_GET_SERIALIZATION_RESPONSE, CREDENTIAL_PROVIDER_NO_DEFAULT,
    CREDENTIAL_PROVIDER_STATUS_ICON, CREDENTIAL_PROVIDER_USAGE_SCENARIO, ICredentialProvider,
    ICredentialProvider_Impl, ICredentialProviderCredential, ICredentialProviderCredential_Impl,
    ICredentialProviderCredential2, ICredentialProviderCredential2_Impl,
    ICredentialProviderCredentialEvents, ICredentialProviderEvents, ICredentialProviderSetUserArray,
    ICredentialProviderSetUserArray_Impl, ICredentialProviderUserArray,
};
use windows::core::{BOOL, Error, GUID, HRESULT, Interface, PCWSTR, PWSTR, Result, implement, w};
use zeroize::Zeroize;

use crate::protocol::{
    CREDPROV_CLSID_STR, CREDPROV_FRIENDLY_NAME, CREDPROV_PIPE_NAME, PipeRequest, PipeResponse,
    describe_ntstatus, format_logon_username, normalize_account_match_key,
};

/// Hatch Credential Provider CLSID: `{7B91E4A2-5D3C-4F81-9E2A-4C8B1D6F30A1}`
pub const CLSID_HATCH_CREDPROV: GUID = GUID::from_u128(0x7B91_E4A2_5D3C_4F81_9E2A_4C8B_1D6F_30A1);
/// COM 标准 `StdGlobalInterfaceTable` CLSID: `{00000323-0000-0000-C000-000000000046}`
const CLSID_STD_GLOBAL_INTERFACE_TABLE: GUID =
    GUID::from_u128(0x0000_0323_0000_0000_C000_0000_0000_0046);
/// `propkey.h`: `PKEY_Identity_UserName` (`System.Identity.UserName`)
const PKEY_IDENTITY_USER_NAME: PROPERTYKEY = PROPERTYKEY {
    fmtid: GUID::from_u128(0xC432_2503_78CA_49C6_9ACC_A68E_2AFD_7B6B),
    pid: 100,
};
/// `propkey.h`: `PKEY_Identity_QualifiedUserName` (`System.Identity.QualifiedUserName`)
const PKEY_IDENTITY_QUALIFIED_USER_NAME: PROPERTYKEY = PROPERTYKEY {
    fmtid: GUID::from_u128(0xDA52_0E51_F4E9_4739_AC82_02E0_A95C_9030),
    pid: 100,
};

fn dec_lock_count() {
    let mut cur = DLL_LOCK_COUNT.load(Ordering::SeqCst);
    while cur > 0 {
        match DLL_LOCK_COUNT.compare_exchange_weak(cur, cur - 1, Ordering::SeqCst, Ordering::SeqCst)
        {
            Ok(_) => break,
            Err(next) => cur = next,
        }
    }
}

const SDDL_SYSTEM_ONLY: PCWSTR = w!("D:P(A;;GA;;;SY)");
const READ_BUFFER_BYTES: usize = 8 * 1024;
const DLL_PROCESS_ATTACH: u32 = 1;

static DLL_MODULE: AtomicIsize = AtomicIsize::new(0);
static DLL_LOCK_COUNT: AtomicU32 = AtomicU32::new(0);

// ---------------------------------------------------------------------------
// 轻量文件日志（绝不记录密码）
// ---------------------------------------------------------------------------

fn log_path() -> PathBuf {
    let base = std::env::var_os("ProgramData")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(r"C:\ProgramData"));
    base.join("MacRemoteDesktop").join("credprov.log")
}

fn log_line(msg: &str) {
    let path = log_path();
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(&path) {
        let secs = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let pid = std::process::id();
        let _ = writeln!(file, "[{secs}][pid={pid}] {msg}");
    }
}

// ---------------------------------------------------------------------------
// DLL 入口与标准 COM 导出
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub extern "system" fn DllMain(module: HMODULE, reason: u32, _reserved: *mut c_void) -> BOOL {
    if reason == DLL_PROCESS_ATTACH {
        DLL_MODULE.store(module.0 as isize, Ordering::SeqCst);
    }
    BOOL(1)
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn DllCanUnloadNow() -> HRESULT {
    if DLL_LOCK_COUNT.load(Ordering::SeqCst) == 0 {
        S_OK
    } else {
        S_FALSE
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn DllGetClassObject(
    rclsid: *const GUID,
    riid: *const GUID,
    ppv: *mut *mut c_void,
) -> HRESULT {
    if ppv.is_null() {
        return E_POINTER;
    }
    unsafe {
        *ppv = ptr::null_mut();
    }
    if rclsid.is_null() || riid.is_null() {
        return E_INVALIDARG;
    }
    let clsid = unsafe { *rclsid };
    if clsid != CLSID_HATCH_CREDPROV {
        return CLASS_E_CLASSNOTAVAILABLE;
    }

    log_line("DllGetClassObject: creating HatchClassFactory");
    let factory: IClassFactory = HatchClassFactory.into();
    unsafe { factory.query(riid, ppv) }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn DllRegisterServer() -> HRESULT {
    match register_in_registry() {
        Ok(()) => {
            log_line("DllRegisterServer: registered successfully");
            S_OK
        }
        Err(err) => {
            log_line(&format!("DllRegisterServer failed: {err:?}"));
            err.code()
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "system" fn DllUnregisterServer() -> HRESULT {
    match unregister_in_registry() {
        Ok(()) => {
            log_line("DllUnregisterServer: unregistered successfully");
            S_OK
        }
        Err(err) => {
            log_line(&format!("DllUnregisterServer failed: {err:?}"));
            err.code()
        }
    }
}

fn current_dll_path() -> Result<String> {
    let raw = DLL_MODULE.load(Ordering::SeqCst);
    let module = if raw != 0 {
        Some(HMODULE(raw as *mut c_void))
    } else {
        None
    };
    let mut buf = vec![0u16; 1024];
    let len = unsafe { GetModuleFileNameW(module, &mut buf) } as usize;
    if len == 0 {
        return Err(Error::from_thread());
    }
    Ok(String::from_utf16_lossy(&buf[..len]))
}

fn reg_set_sz(root: HKEY, subkey: &str, name: Option<&str>, value: &str) -> Result<()> {
    let subkey_w = to_wide(subkey);
    let mut hkey = HKEY::default();
    unsafe {
        RegCreateKeyExW(
            root,
            PCWSTR(subkey_w.as_ptr()),
            Some(0),
            None,
            REG_OPTION_NON_VOLATILE,
            KEY_WRITE,
            None,
            &mut hkey,
            None,
        )
        .ok()?;
    }
    let name_w = name.map(to_wide);
    let value_w = to_wide(value);
    let bytes = unsafe {
        std::slice::from_raw_parts(value_w.as_ptr() as *const u8, value_w.len() * size_of::<u16>())
    };
    let res = unsafe {
        RegSetValueExW(
            hkey,
            name_w
                .as_ref()
                .map_or(PCWSTR::null(), |v| PCWSTR(v.as_ptr())),
            Some(0),
            REG_SZ,
            Some(bytes),
        )
        .ok()
    };
    unsafe {
        let _ = RegCloseKey(hkey);
    }
    res
}

fn register_in_registry() -> Result<()> {
    let dll_path = current_dll_path()?;
    register_dll_at_path(&dll_path)
}

/// 将指定路径的 `mrd_credprov.dll` 注册为 Windows Credential Provider（需管理员权限）。
pub fn register_dll_at_path(dll_path: &str) -> Result<()> {
    let clsid_key = format!(r"SOFTWARE\Classes\CLSID\{CREDPROV_CLSID_STR}");
    let inproc_key = format!(r"{clsid_key}\InprocServer32");
    let cp_key = format!(
        r"SOFTWARE\Microsoft\Windows\CurrentVersion\Authentication\Credential Providers\{CREDPROV_CLSID_STR}"
    );
    reg_set_sz(HKEY_LOCAL_MACHINE, &clsid_key, None, CREDPROV_FRIENDLY_NAME)?;
    reg_set_sz(HKEY_LOCAL_MACHINE, &inproc_key, None, dll_path)?;
    reg_set_sz(
        HKEY_LOCAL_MACHINE,
        &inproc_key,
        Some("ThreadingModel"),
        "Apartment",
    )?;
    reg_set_sz(HKEY_LOCAL_MACHINE, &cp_key, None, CREDPROV_FRIENDLY_NAME)?;
    Ok(())
}

/// 从注册表移除 Hatch Credential Provider（需管理员权限）。
pub fn unregister_from_registry() -> Result<()> {
    unregister_in_registry()
}

/// 通过本机 SYSTEM 专用命名管道 `\\.\pipe\hatch-credprov` 向 `LogonUI` 里的 DLL 发送请求。
///
/// 仅 `LocalSystem` 进程（如 `mrd-service` 或 `mrd-host --secure-desktop`）可成功连接。
pub fn send_pipe_request(request: &PipeRequest, wait_timeout_ms: u32) -> std::result::Result<PipeResponse, String> {
    let name_w = to_wide(CREDPROV_PIPE_NAME);
    let _ = unsafe { WaitNamedPipeW(PCWSTR(name_w.as_ptr()), wait_timeout_ms) };

    let handle = unsafe {
        CreateFileW(
            PCWSTR(name_w.as_ptr()),
            (FILE_GENERIC_READ | FILE_GENERIC_WRITE).0,
            FILE_SHARE_NONE,
            None,
            OPEN_EXISTING,
            Default::default(),
            None,
        )
    }
    .map_err(|err| {
        format!(
            "无法连接凭据提供程序管道 {CREDPROV_PIPE_NAME}（{err}）。请确认已运行 `mrd-service --install-credprov` 且 Windows 正处于登录/锁屏界面"
        )
    })?;

    let mode = PIPE_READMODE_MESSAGE;
    let _ = unsafe { SetNamedPipeHandleState(handle, Some(&mode), None, None) };

    let mut payload = serde_json::to_string(request).map_err(|e| format!("序列化请求失败：{e}"))?;
    payload.push('\n');

    let mut written = 0u32;
    let write_res = unsafe { WriteFile(handle, Some(payload.as_bytes()), Some(&mut written), None) };
    payload.zeroize();
    if let Err(err) = write_res {
        unsafe {
            let _ = CloseHandle(handle);
        }
        return Err(format!("写入凭据提供程序管道失败：{err}"));
    }

    let mut buf = vec![0u8; READ_BUFFER_BYTES];
    let mut read_len = 0u32;
    let read_res = unsafe { ReadFile(handle, Some(&mut buf), Some(&mut read_len), None) };
    unsafe {
        let _ = CloseHandle(handle);
    }
    if let Err(err) = read_res {
        return Err(format!("读取凭据提供程序应答失败：{err}"));
    }
    let text = String::from_utf8_lossy(&buf[..read_len as usize]);
    serde_json::from_str::<PipeResponse>(text.trim())
        .map_err(|e| format!("解析凭据提供程序应答失败：{e}（原始：{text}）"))
}

fn unregister_in_registry() -> Result<()> {
    let clsid_key = to_wide(&format!(r"SOFTWARE\Classes\CLSID\{CREDPROV_CLSID_STR}"));
    let cp_key = to_wide(&format!(
        r"SOFTWARE\Microsoft\Windows\CurrentVersion\Authentication\Credential Providers\{CREDPROV_CLSID_STR}"
    ));
    unsafe {
        let _ = RegDeleteTreeW(HKEY_LOCAL_MACHINE, PCWSTR(cp_key.as_ptr()));
        let _ = RegDeleteTreeW(HKEY_LOCAL_MACHINE, PCWSTR(clsid_key.as_ptr()));
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// IClassFactory
// ---------------------------------------------------------------------------

#[implement(IClassFactory)]
struct HatchClassFactory;

#[allow(non_snake_case)]
impl IClassFactory_Impl for HatchClassFactory_Impl {
    fn CreateInstance(
        &self,
        punkouter: windows_core::Ref<'_, windows_core::IUnknown>,
        riid: *const GUID,
        ppvobject: *mut *mut c_void,
    ) -> Result<()> {
        if ppvobject.is_null() {
            return Err(E_POINTER.into());
        }
        unsafe {
            *ppvobject = ptr::null_mut();
        }
        if punkouter.is_some() {
            return Err(CLASS_E_NOAGGREGATION.into());
        }
        if riid.is_null() {
            return Err(E_INVALIDARG.into());
        }
        let provider: ICredentialProvider = HatchProvider::new().into();
        let hr = unsafe { provider.query(riid, ppvobject) };
        hr.ok()
    }

    fn LockServer(&self, flock: BOOL) -> Result<()> {
        if flock.as_bool() {
            DLL_LOCK_COUNT.fetch_add(1, Ordering::SeqCst);
        } else {
            dec_lock_count();
        }
        Ok(())
    }
}

// ---------------------------------------------------------------------------
// 共享状态（Provider ↔ 管道线程 ↔ Credential）
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct KnownUser {
    sid: String,
    match_key: String,
    raw_name: String,
}

struct PendingLogon {
    user: String,
    password: String,
    domain: Option<String>,
    sid: Option<String>,
    reply_tx: Option<SyncSender<PipeResponse>>,
    /// 只要 `GetSerialization` 消费过一次就置 true，避免认证失败时陷入自动登录死循环。
    consumed: bool,
}

impl Drop for PendingLogon {
    fn drop(&mut self) {
        self.user.zeroize();
        self.password.zeroize();
        if let Some(d) = &mut self.domain {
            d.zeroize();
        }
    }
}

struct SharedState {
    usage: CREDENTIAL_PROVIDER_USAGE_SCENARIO,
    advise_context: usize,
    git_cookie: u32,
    known_users: Vec<KnownUser>,
    pending: Option<PendingLogon>,
}

impl SharedState {
    fn new() -> Self {
        Self {
            usage: CREDENTIAL_PROVIDER_USAGE_SCENARIO(0),
            advise_context: 0,
            git_cookie: 0,
            known_users: Vec::new(),
            pending: None,
        }
    }

    fn resolve_sid(&self, user: &str, domain: Option<&str>) -> Option<String> {
        let key = normalize_account_match_key(user);
        if let Some(found) = self
            .known_users
            .iter()
            .find(|u| u.match_key == key || u.raw_name.eq_ignore_ascii_case(user.trim()))
        {
            return Some(found.sid.clone());
        }
        let full = format_logon_username(user, domain, local_computer_name().as_deref());
        lookup_account_sid(&full).or_else(|| lookup_account_sid(user.trim()))
    }
}

// ---------------------------------------------------------------------------
// HatchProvider: ICredentialProvider + ICredentialProviderSetUserArray
// ---------------------------------------------------------------------------

#[implement(ICredentialProvider, ICredentialProviderSetUserArray)]
struct HatchProvider {
    state: Arc<Mutex<SharedState>>,
    stop: Arc<AtomicBool>,
    pipe_thread: Mutex<Option<JoinHandle<()>>>,
}

impl HatchProvider {
    fn new() -> Self {
        DLL_LOCK_COUNT.fetch_add(1, Ordering::SeqCst);
        Self {
            state: Arc::new(Mutex::new(SharedState::new())),
            stop: Arc::new(AtomicBool::new(false)),
            pipe_thread: Mutex::new(None),
        }
    }

    fn stop_pipe_server(&self) {
        self.stop.store(true, Ordering::SeqCst);
        wake_pipe_server();
        if let Ok(mut guard) = self.pipe_thread.lock() {
            if let Some(handle) = guard.take() {
                let _ = handle.join();
            }
        }
    }
}

impl Drop for HatchProvider {
    fn drop(&mut self) {
        self.stop_pipe_server();
        if let Ok(mut guard) = self.state.lock() {
            if guard.git_cookie != 0 {
                revoke_git_cookie(guard.git_cookie);
                guard.git_cookie = 0;
            }
            guard.pending = None;
        }
        dec_lock_count();
    }
}

#[allow(non_snake_case)]
impl ICredentialProviderSetUserArray_Impl for HatchProvider_Impl {
    fn SetUserArray(
        &self,
        users: windows_core::Ref<'_, ICredentialProviderUserArray>,
    ) -> Result<()> {
        let Some(users) = users.as_ref() else {
            return Ok(());
        };
        let count = unsafe { users.GetCount() }.unwrap_or(0);
        let mut collected = Vec::new();
        for idx in 0..count {
            let Ok(user) = (unsafe { users.GetAt(idx) }) else {
                continue;
            };
            let sid = unsafe { user.GetSid() }
                .ok()
                .and_then(|pw| take_cotask_pwstr(pw));
            let name = unsafe { user.GetStringValue(&PKEY_IDENTITY_QUALIFIED_USER_NAME) }
                .ok()
                .and_then(|pw| take_cotask_pwstr(pw))
                .or_else(|| {
                    unsafe { user.GetStringValue(&PKEY_IDENTITY_USER_NAME) }
                        .ok()
                        .and_then(|pw| take_cotask_pwstr(pw))
                })
                .unwrap_or_default();
            if let Some(sid) = sid {
                let match_key = normalize_account_match_key(&name);
                collected.push(KnownUser {
                    sid,
                    match_key,
                    raw_name: name,
                });
            }
        }
        log_line(&format!("SetUserArray: cached {} users", collected.len()));
        if let Ok(mut guard) = self.state.lock() {
            guard.known_users = collected;
        }
        Ok(())
    }
}

#[allow(non_snake_case)]
impl ICredentialProvider_Impl for HatchProvider_Impl {
    fn SetUsageScenario(
        &self,
        cpus: CREDENTIAL_PROVIDER_USAGE_SCENARIO,
        _dwflags: u32,
    ) -> Result<()> {
        if cpus == CPUS_LOGON || cpus == CPUS_UNLOCK_WORKSTATION {
            log_line(&format!("SetUsageScenario: accepted cpus={}", cpus.0));
            if let Ok(mut guard) = self.state.lock() {
                guard.usage = cpus;
            }
            Ok(())
        } else {
            Err(E_NOTIMPL.into())
        }
    }

    fn SetSerialization(
        &self,
        _pcpcs: *const CREDENTIAL_PROVIDER_CREDENTIAL_SERIALIZATION,
    ) -> Result<()> {
        Ok(())
    }

    fn Advise(
        &self,
        pcpe: windows_core::Ref<'_, ICredentialProviderEvents>,
        upadvisecontext: usize,
    ) -> Result<()> {
        self.stop_pipe_server();
        self.stop.store(false, Ordering::SeqCst);

        let cookie = if let Some(events) = pcpe.as_ref() {
            register_in_git(events).unwrap_or(0)
        } else {
            0
        };

        if let Ok(mut guard) = self.state.lock() {
            if guard.git_cookie != 0 {
                revoke_git_cookie(guard.git_cookie);
            }
            guard.git_cookie = cookie;
            guard.advise_context = upadvisecontext;
        }
        log_line(&format!(
            "Advise: registered git_cookie={cookie}, starting pipe server"
        ));

        let state = self.state.clone();
        let stop = self.stop.clone();
        if let Ok(handle) = thread::Builder::new()
            .name("hatch-credprov-pipe".into())
            .spawn(move || pipe_server_loop(state, stop))
        {
            if let Ok(mut slot) = self.pipe_thread.lock() {
                *slot = Some(handle);
            }
        }
        Ok(())
    }

    fn UnAdvise(&self) -> Result<()> {
        log_line("UnAdvise: stopping pipe server");
        self.stop_pipe_server();
        if let Ok(mut guard) = self.state.lock() {
            if guard.git_cookie != 0 {
                revoke_git_cookie(guard.git_cookie);
                guard.git_cookie = 0;
            }
            guard.advise_context = 0;
            if let Some(mut pending) = guard.pending.take() {
                if let Some(tx) = pending.reply_tx.take() {
                    let _ = tx.send(PipeResponse::err("LogonUI 已退出或取消登录", None));
                }
            }
        }
        Ok(())
    }

    fn GetFieldDescriptorCount(&self) -> Result<u32> {
        Ok(1)
    }

    fn GetFieldDescriptorAt(
        &self,
        dwindex: u32,
    ) -> Result<*mut CREDENTIAL_PROVIDER_FIELD_DESCRIPTOR> {
        if dwindex != 0 {
            return Err(E_INVALIDARG.into());
        }
        unsafe {
            let ptr = CoTaskMemAlloc(size_of::<CREDENTIAL_PROVIDER_FIELD_DESCRIPTOR>())
                as *mut CREDENTIAL_PROVIDER_FIELD_DESCRIPTOR;
            if ptr.is_null() {
                return Err(E_OUTOFMEMORY.into());
            }
            let label = alloc_cotask_pwstr("Hatch Remote Login")?;
            *ptr = CREDENTIAL_PROVIDER_FIELD_DESCRIPTOR {
                dwFieldID: 0,
                cpft: CPFT_SMALL_TEXT,
                pszLabel: label,
                guidFieldType: GUID::zeroed(),
            };
            Ok(ptr)
        }
    }

    fn GetCredentialCount(
        &self,
        pdwcount: *mut u32,
        pdwdefault: *mut u32,
        pbautologonwithdefault: *mut BOOL,
    ) -> Result<()> {
        if pdwcount.is_null() || pdwdefault.is_null() || pbautologonwithdefault.is_null() {
            return Err(E_POINTER.into());
        }
        let has_ready = self
            .state
            .lock()
            .ok()
            .and_then(|g| g.pending.as_ref().map(|p| !p.consumed))
            .unwrap_or(false);

        unsafe {
            if has_ready {
                *pdwcount = 1;
                *pdwdefault = 0;
                *pbautologonwithdefault = BOOL(1);
                log_line("GetCredentialCount -> count=1 default=0 autoLogon=TRUE");
            } else {
                *pdwcount = 0;
                *pdwdefault = CREDENTIAL_PROVIDER_NO_DEFAULT;
                *pbautologonwithdefault = BOOL(0);
            }
        }
        Ok(())
    }

    fn GetCredentialAt(&self, dwindex: u32) -> Result<ICredentialProviderCredential> {
        if dwindex != 0 {
            return Err(E_INVALIDARG.into());
        }
        let cred = HatchCredential {
            state: self.state.clone(),
            reply_tx: Mutex::new(None),
        };
        Ok(cred.into())
    }
}

// ---------------------------------------------------------------------------
// HatchCredential: ICredentialProviderCredential + ICredentialProviderCredential2
// ---------------------------------------------------------------------------

#[implement(ICredentialProviderCredential, ICredentialProviderCredential2)]
struct HatchCredential {
    state: Arc<Mutex<SharedState>>,
    reply_tx: Mutex<Option<SyncSender<PipeResponse>>>,
}

#[allow(non_snake_case)]
impl ICredentialProviderCredential2_Impl for HatchCredential_Impl {
    fn GetUserSid(&self) -> Result<PWSTR> {
        let sid = self
            .state
            .lock()
            .ok()
            .and_then(|g| g.pending.as_ref().and_then(|p| p.sid.clone()));
        match sid {
            Some(sid) => {
                log_line(&format!("GetUserSid -> {sid}"));
                alloc_cotask_pwstr(&sid)
            }
            None => {
                log_line("GetUserSid -> S_FALSE (other user)");
                Err(S_FALSE.into())
            }
        }
    }
}

#[allow(non_snake_case)]
impl ICredentialProviderCredential_Impl for HatchCredential_Impl {
    fn Advise(
        &self,
        _pcpce: windows_core::Ref<'_, ICredentialProviderCredentialEvents>,
    ) -> Result<()> {
        Ok(())
    }

    fn UnAdvise(&self) -> Result<()> {
        Ok(())
    }

    fn SetSelected(&self) -> Result<BOOL> {
        Ok(BOOL(1))
    }

    fn SetDeselected(&self) -> Result<()> {
        Ok(())
    }

    fn GetFieldState(
        &self,
        dwfieldid: u32,
        pcpfs: *mut CREDENTIAL_PROVIDER_FIELD_STATE,
        pcpfis: *mut CREDENTIAL_PROVIDER_FIELD_INTERACTIVE_STATE,
    ) -> Result<()> {
        if dwfieldid != 0 {
            return Err(E_INVALIDARG.into());
        }
        if !pcpfs.is_null() {
            unsafe {
                *pcpfs = CPFS_DISPLAY_IN_SELECTED_TILE;
            }
        }
        if !pcpfis.is_null() {
            unsafe {
                *pcpfis = CPFIS_NONE;
            }
        }
        Ok(())
    }

    fn GetStringValue(&self, dwfieldid: u32) -> Result<PWSTR> {
        if dwfieldid != 0 {
            return Err(E_INVALIDARG.into());
        }
        alloc_cotask_pwstr("Hatch 正在验证登录…")
    }

    fn GetBitmapValue(&self, _dwfieldid: u32) -> Result<HBITMAP> {
        Err(E_NOTIMPL.into())
    }

    fn GetCheckboxValue(
        &self,
        _dwfieldid: u32,
        _pbchecked: *mut BOOL,
        _ppszlabel: *mut PWSTR,
    ) -> Result<()> {
        Err(E_NOTIMPL.into())
    }

    fn GetSubmitButtonValue(&self, _dwfieldid: u32) -> Result<u32> {
        Err(E_NOTIMPL.into())
    }

    fn GetComboBoxValueCount(
        &self,
        _dwfieldid: u32,
        _pcitems: *mut u32,
        _pdwselecteditem: *mut u32,
    ) -> Result<()> {
        Err(E_NOTIMPL.into())
    }

    fn GetComboBoxValueAt(&self, _dwfieldid: u32, _dwitem: u32) -> Result<PWSTR> {
        Err(E_NOTIMPL.into())
    }

    fn SetStringValue(&self, _dwfieldid: u32, _psz: &PCWSTR) -> Result<()> {
        Err(E_NOTIMPL.into())
    }

    fn SetCheckboxValue(&self, _dwfieldid: u32, _bchecked: BOOL) -> Result<()> {
        Err(E_NOTIMPL.into())
    }

    fn SetComboBoxSelectedValue(&self, _dwfieldid: u32, _dwselecteditem: u32) -> Result<()> {
        Err(E_NOTIMPL.into())
    }

    fn CommandLinkClicked(&self, _dwfieldid: u32) -> Result<()> {
        Ok(())
    }

    fn GetSerialization(
        &self,
        pcpgsr: *mut CREDENTIAL_PROVIDER_GET_SERIALIZATION_RESPONSE,
        pcpcs: *mut CREDENTIAL_PROVIDER_CREDENTIAL_SERIALIZATION,
        ppwszoptionalstatustext: *mut PWSTR,
        pcpsioptionalstatusicon: *mut CREDENTIAL_PROVIDER_STATUS_ICON,
    ) -> Result<()> {
        if pcpgsr.is_null() || pcpcs.is_null() {
            return Err(E_POINTER.into());
        }
        unsafe {
            *pcpgsr = CPGSR_NO_CREDENTIAL_NOT_FINISHED;
            *pcpcs = CREDENTIAL_PROVIDER_CREDENTIAL_SERIALIZATION::default();
            if !ppwszoptionalstatustext.is_null() {
                *ppwszoptionalstatustext = PWSTR::null();
            }
            if !pcpsioptionalstatusicon.is_null() {
                *pcpsioptionalstatusicon = CPSI_NONE;
            }
        }

        // 取出并立刻擦除内存里的明文密码，确保最多序列化一次。
        let (mut user, mut password, mut domain, reply_tx) = {
            let Ok(mut guard) = self.state.lock() else {
                return Ok(());
            };
            let Some(pending) = guard.pending.as_mut() else {
                return Ok(());
            };
            if pending.consumed {
                return Ok(());
            }
            pending.consumed = true;
            let user = std::mem::take(&mut pending.user);
            let password = std::mem::take(&mut pending.password);
            let domain = pending.domain.take();
            let reply_tx = pending.reply_tx.take();
            (user, password, domain, reply_tx)
        };

        if let Ok(mut slot) = self.reply_tx.lock() {
            *slot = reply_tx;
        }

        let full_user = format_logon_username(&user, domain.as_deref(), local_computer_name().as_deref());
        log_line(&format!("GetSerialization: packing credentials for {full_user}"));

        let pack_result = (|| -> Result<(u32, Vec<u8>)> {
            let auth_pkg = lookup_negotiate_package()?;
            let blob = pack_auth_buffer(&full_user, &password)?;
            Ok((auth_pkg, blob))
        })();

        user.zeroize();
        password.zeroize();
        if let Some(mut d) = domain.take() {
            d.zeroize();
        }

        match pack_result {
            Ok((auth_pkg, mut blob)) => unsafe {
                let mem = CoTaskMemAlloc(blob.len()) as *mut u8;
                if mem.is_null() {
                    blob.zeroize();
                    self.send_reply(PipeResponse::err("CoTaskMemAlloc 分配认证缓冲失败", None));
                    return Err(E_OUTOFMEMORY.into());
                }
                ptr::copy_nonoverlapping(blob.as_ptr(), mem, blob.len());
                let cb = blob.len() as u32;
                blob.zeroize();

                (*pcpcs).ulAuthenticationPackage = auth_pkg;
                (*pcpcs).clsidCredentialProvider = CLSID_HATCH_CREDPROV;
                (*pcpcs).cbSerialization = cb;
                (*pcpcs).rgbSerialization = mem;
                *pcpgsr = CPGSR_RETURN_CREDENTIAL_FINISHED;
                log_line(&format!(
                    "GetSerialization: returned {cb} bytes (auth_pkg={auth_pkg})"
                ));
                Ok(())
            },
            Err(err) => {
                log_line(&format!("GetSerialization failed: {err:?}"));
                self.send_reply(PipeResponse::err(
                    format!("打包 Windows 认证凭据失败：{err}"),
                    None,
                ));
                Ok(())
            }
        }
    }

    fn ReportResult(
        &self,
        ntsstatus: NTSTATUS,
        ntssubstatus: NTSTATUS,
        ppwszoptionalstatustext: *mut PWSTR,
        pcpsioptionalstatusicon: *mut CREDENTIAL_PROVIDER_STATUS_ICON,
    ) -> Result<()> {
        if !ppwszoptionalstatustext.is_null() {
            unsafe {
                *ppwszoptionalstatustext = PWSTR::null();
            }
        }
        if !pcpsioptionalstatusicon.is_null() {
            unsafe {
                *pcpsioptionalstatusicon = CPSI_NONE;
            }
        }

        let status_code = ntsstatus.0;
        let sub_code = ntssubstatus.0;
        log_line(&format!(
            "ReportResult: status=0x{:08X} substatus=0x{:08X}",
            status_code as u32, sub_code as u32
        ));

        if let Ok(mut guard) = self.state.lock() {
            guard.pending = None;
        }

        if status_code == 0 {
            self.send_reply(PipeResponse::ok(Some("Windows 登录/解锁成功".into())));
        } else {
            let msg = describe_ntstatus(status_code, sub_code);
            self.send_reply(PipeResponse::err(msg, Some(status_code as u32)));
        }
        Ok(())
    }
}

impl HatchCredential_Impl {
    fn send_reply(&self, resp: PipeResponse) {
        if let Ok(mut guard) = self.reply_tx.lock() {
            if let Some(tx) = guard.take() {
                let _ = tx.send(resp);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// SYSTEM-only 命名管道服务线程
// ---------------------------------------------------------------------------

fn pipe_server_loop(state: Arc<Mutex<SharedState>>, stop: Arc<AtomicBool>) {
    unsafe {
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
    }
    log_line(&format!("pipe server listening on {CREDPROV_PIPE_NAME}"));

    while !stop.load(Ordering::SeqCst) {
        let pipe = match create_system_only_pipe() {
            Ok(h) => h,
            Err(err) => {
                log_line(&format!("CreateNamedPipeW failed: {err:?}"));
                thread::sleep(Duration::from_millis(500));
                continue;
            }
        };

        let connected = unsafe { ConnectNamedPipe(pipe, None) };
        let ok = connected.is_ok()
            || unsafe { GetLastError() } == ERROR_PIPE_CONNECTED;
        if !ok || stop.load(Ordering::SeqCst) {
            unsafe {
                let _ = CloseHandle(pipe);
            }
            continue;
        }

        handle_pipe_client(pipe, &state);
        unsafe {
            let _ = DisconnectNamedPipe(pipe);
            let _ = CloseHandle(pipe);
        }
    }

    log_line("pipe server exiting");
    unsafe {
        CoUninitialize();
    }
}

fn handle_pipe_client(pipe: HANDLE, state: &Arc<Mutex<SharedState>>) {
    let mut buf = vec![0u8; READ_BUFFER_BYTES];
    let mut read_len = 0u32;
    let res = unsafe { ReadFile(pipe, Some(&mut buf), Some(&mut read_len), None) };
    if res.is_err() || read_len == 0 {
        let err = unsafe { GetLastError() };
        if err != ERROR_BROKEN_PIPE {
            log_line(&format!("ReadFile failed: {err:?}"));
        }
        return;
    }

    let raw = String::from_utf8_lossy(&buf[..read_len as usize]);
    let line = raw.trim();
    if line.is_empty() {
        return;
    }

    let response = match serde_json::from_str::<PipeRequest>(line) {
        Ok(PipeRequest::Ping) => PipeResponse::ok(Some("hatch-credprov ready".into())),
        Ok(ref req @ PipeRequest::Logon { .. }) => {
            if let PipeRequest::Logon {
                user,
                password,
                domain,
            } = req
            {
                process_logon_request(state, user.clone(), password.clone(), domain.clone())
            } else {
                unreachable!()
            }
        }
        Err(err) => PipeResponse::err(format!("无效请求：{err}"), None),
    };
    buf.zeroize();

    if let Ok(mut json) = serde_json::to_string(&response) {
        json.push('\n');
        let mut written = 0u32;
        let _ = unsafe { WriteFile(pipe, Some(json.as_bytes()), Some(&mut written), None) };
    }
}

fn process_logon_request(
    state: &Arc<Mutex<SharedState>>,
    user: String,
    password: String,
    domain: Option<String>,
) -> PipeResponse {
    if user.trim().is_empty() || password.is_empty() {
        return PipeResponse::err("账号或密码为空", None);
    }

    let (tx, rx) = mpsc::sync_channel::<PipeResponse>(1);
    let (cookie, advise_ctx) = {
        let Ok(mut guard) = state.lock() else {
            return PipeResponse::err("内部锁异常", None);
        };
        if guard.git_cookie == 0 {
            return PipeResponse::err("LogonUI 尚未绑定事件回调", None);
        }
        let sid = guard.resolve_sid(&user, domain.as_deref());
        log_line(&format!(
            "pipe Logon: user={} sid={}",
            user.trim(),
            sid.as_deref().unwrap_or("<none>")
        ));
        guard.pending = Some(PendingLogon {
            user,
            password,
            domain,
            sid,
            reply_tx: Some(tx),
            consumed: false,
        });
        (guard.git_cookie, guard.advise_context)
    };

    if let Err(err) = notify_credentials_changed(cookie, advise_ctx) {
        log_line(&format!("CredentialsChanged failed: {err:?}"));
        if let Ok(mut guard) = state.lock() {
            guard.pending = None;
        }
        return PipeResponse::err(format!("通知 LogonUI 刷新凭据失败：{err}"), None);
    }

    match rx.recv_timeout(Duration::from_secs(15)) {
        Ok(resp) => resp,
        Err(_) => {
            log_line("Logon timed out waiting for ReportResult");
            if let Ok(mut guard) = state.lock() {
                guard.pending = None;
            }
            PipeResponse::err(
                "等待 Windows 登录校验超时（15 秒）；请确认目标机器正处于锁屏或登录界面",
                None,
            )
        }
    }
}

fn create_system_only_pipe() -> Result<HANDLE> {
    let mut sd = PSECURITY_DESCRIPTOR::default();
    unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            SDDL_SYSTEM_ONLY,
            SDDL_REVISION_1,
            &mut sd,
            None,
        )?;
    }
    let sa = SECURITY_ATTRIBUTES {
        nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: sd.0,
        bInheritHandle: BOOL(0),
    };
    let name_w = to_wide(CREDPROV_PIPE_NAME);
    let handle = unsafe {
        CreateNamedPipeW(
            PCWSTR(name_w.as_ptr()),
            PIPE_ACCESS_DUPLEX,
            PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
            PIPE_UNLIMITED_INSTANCES,
            READ_BUFFER_BYTES as u32,
            READ_BUFFER_BYTES as u32,
            0,
            Some(&sa),
        )
    };
    unsafe {
        if !sd.0.is_null() {
            let _ = LocalFree(Some(HLOCAL(sd.0)));
        }
    }
    if handle.is_invalid() {
        return Err(Error::from_thread());
    }
    Ok(handle)
}

/// 唤醒正阻塞在 `ConnectNamedPipe` 的监听线程。
fn wake_pipe_server() {
    let name_w = to_wide(CREDPROV_PIPE_NAME);
    if let Ok(h) = unsafe {
        CreateFileW(
            PCWSTR(name_w.as_ptr()),
            (FILE_GENERIC_READ | FILE_GENERIC_WRITE).0,
            FILE_SHARE_NONE,
            None,
            OPEN_EXISTING,
            Default::default(),
            None,
        )
    } {
        unsafe {
            let _ = CloseHandle(h);
        }
    }
}

// ---------------------------------------------------------------------------
// COM GlobalInterfaceTable 与 LSA/CredPack 辅助函数
// ---------------------------------------------------------------------------

fn register_in_git(events: &ICredentialProviderEvents) -> Result<u32> {
    unsafe {
        let git: IGlobalInterfaceTable =
            CoCreateInstance(&CLSID_STD_GLOBAL_INTERFACE_TABLE, None, CLSCTX_INPROC_SERVER)?;
        git.RegisterInterfaceInGlobal(events, &ICredentialProviderEvents::IID)
    }
}

fn revoke_git_cookie(cookie: u32) {
    unsafe {
        if let Ok(git) = CoCreateInstance::<_, IGlobalInterfaceTable>(
            &CLSID_STD_GLOBAL_INTERFACE_TABLE,
            None,
            CLSCTX_INPROC_SERVER,
        ) {
            let _ = git.RevokeInterfaceFromGlobal(cookie);
        }
    }
}

fn notify_credentials_changed(cookie: u32, advise_context: usize) -> Result<()> {
    unsafe {
        let git: IGlobalInterfaceTable =
            CoCreateInstance(&CLSID_STD_GLOBAL_INTERFACE_TABLE, None, CLSCTX_INPROC_SERVER)?;
        let mut raw: *mut c_void = ptr::null_mut();
        git.GetInterfaceFromGlobal(cookie, &ICredentialProviderEvents::IID, &mut raw)?;
        if raw.is_null() {
            return Err(E_POINTER.into());
        }
        let events = ICredentialProviderEvents::from_raw(raw);
        events.CredentialsChanged(advise_context)
    }
}

fn lookup_negotiate_package() -> Result<u32> {
    let mut lsa = HANDLE::default();
    unsafe {
        let status = LsaConnectUntrusted(&mut lsa);
        if status.0 != 0 {
            return Err(Error::from(HRESULT(status.0)));
        }
    }
    let mut name_bytes = b"Negotiate".to_vec();
    let pkg_name = LSA_STRING {
        Length: name_bytes.len() as u16,
        MaximumLength: name_bytes.len() as u16,
        Buffer: windows::core::PSTR(name_bytes.as_mut_ptr()),
    };
    let mut auth_package = 0u32;
    let status = unsafe { LsaLookupAuthenticationPackage(lsa, &pkg_name, &mut auth_package) };
    unsafe {
        let _ = LsaDeregisterLogonProcess(lsa);
    }
    if status.0 != 0 {
        return Err(Error::from(HRESULT(status.0)));
    }
    Ok(auth_package)
}

fn pack_auth_buffer(user: &str, password: &str) -> Result<Vec<u8>> {
    let mut user_w = to_wide(user);
    let mut pass_w = to_wide(password);
    let mut size = 0u32;
    let first = unsafe {
        CredPackAuthenticationBufferW(
            CRED_PACK_FLAGS(0),
            PWSTR(user_w.as_mut_ptr()),
            PWSTR(pass_w.as_mut_ptr()),
            None,
            &mut size,
        )
    };
    if first.is_err() {
        let err = unsafe { GetLastError() };
        if err != ERROR_INSUFFICIENT_BUFFER || size == 0 {
            user_w.zeroize();
            pass_w.zeroize();
            return Err(Error::from_thread());
        }
    }
    let mut buf = vec![0u8; size as usize];
    let second = unsafe {
        CredPackAuthenticationBufferW(
            CRED_PACK_FLAGS(0),
            PWSTR(user_w.as_mut_ptr()),
            PWSTR(pass_w.as_mut_ptr()),
            Some(buf.as_mut_ptr()),
            &mut size,
        )
    };
    user_w.zeroize();
    pass_w.zeroize();
    second?;
    buf.truncate(size as usize);
    Ok(buf)
}

fn local_computer_name() -> Option<String> {
    let mut len = 0u32;
    let _ = unsafe { GetComputerNameExW(ComputerNameNetBIOS, None, &mut len) };
    if len == 0 {
        return None;
    }
    let mut buf = vec![0u16; len as usize + 1];
    unsafe { GetComputerNameExW(ComputerNameNetBIOS, Some(PWSTR(buf.as_mut_ptr())), &mut len) }
        .ok()?;
    Some(String::from_utf16_lossy(&buf[..len as usize]))
}

fn lookup_account_sid(account: &str) -> Option<String> {
    let account_w = to_wide(account);
    let mut sid_len = 0u32;
    let mut dom_len = 0u32;
    let mut use_kind = SID_NAME_USE::default();
    let _ = unsafe {
        LookupAccountNameW(
            None,
            PCWSTR(account_w.as_ptr()),
            None,
            &mut sid_len,
            None,
            &mut dom_len,
            &mut use_kind,
        )
    };
    if sid_len == 0 {
        return None;
    }
    let mut sid_buf = vec![0u8; sid_len as usize];
    let mut dom_buf = vec![0u16; dom_len as usize + 1];
    let ok = unsafe {
        LookupAccountNameW(
            None,
            PCWSTR(account_w.as_ptr()),
            Some(PSID(sid_buf.as_mut_ptr() as *mut c_void)),
            &mut sid_len,
            Some(PWSTR(dom_buf.as_mut_ptr())),
            &mut dom_len,
            &mut use_kind,
        )
    };
    if ok.is_err() {
        return None;
    }
    let mut sid_str = PWSTR::null();
    unsafe {
        ConvertSidToStringSidW(PSID(sid_buf.as_mut_ptr() as *mut c_void), &mut sid_str).ok()?;
    }
    let result = unsafe { sid_str.to_string().ok() };
    unsafe {
        if !sid_str.0.is_null() {
            let _ = LocalFree(Some(HLOCAL(sid_str.0 as *mut c_void)));
        }
    }
    result
}

fn to_wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

fn alloc_cotask_pwstr(s: &str) -> Result<PWSTR> {
    let wide = to_wide(s);
    let bytes = wide.len() * size_of::<u16>();
    unsafe {
        let ptr = CoTaskMemAlloc(bytes) as *mut u16;
        if ptr.is_null() {
            return Err(E_OUTOFMEMORY.into());
        }
        ptr::copy_nonoverlapping(wide.as_ptr(), ptr, wide.len());
        Ok(PWSTR(ptr))
    }
}

fn take_cotask_pwstr(pw: PWSTR) -> Option<String> {
    if pw.0.is_null() {
        return None;
    }
    let text = unsafe { pw.to_string().ok() };
    unsafe {
        windows::Win32::System::Com::CoTaskMemFree(Some(pw.0 as *const c_void));
    }
    text
}
