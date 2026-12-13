//! 设备长期身份（Ed25519）。

use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use mrd_proto::auth::{
    SigningKey, fingerprint, generate_signing_key, peer_id, signing_key_from_bytes,
    signing_public_key_bytes,
};

pub struct DeviceIdentity {
    signing_key: SigningKey,
    public_key: [u8; 32],
    path: PathBuf,
}

impl DeviceIdentity {
    pub fn load_or_create(path: impl AsRef<Path>) -> Result<Self> {
        let path = path.as_ref().to_path_buf();

        if let Ok(bytes) = fs::read(&path) {
            if let Some(signing_key) = signing_key_from_bytes(&bytes) {
                let public_key = signing_public_key_bytes(&signing_key);
                return Ok(Self {
                    signing_key,
                    public_key,
                    path,
                });
            }
            tracing::warn!(path = %path.display(), "身份文件长度/格式非法，重新生成");
        }

        let signing_key = generate_signing_key();
        let public_key = signing_public_key_bytes(&signing_key);
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)
                .with_context(|| format!("创建身份目录失败: {}", parent.display()))?;
        }
        fs::write(&path, signing_key.to_bytes())
            .with_context(|| format!("写入身份文件失败: {}", path.display()))?;
        restrict_permissions(&path)?;

        Ok(Self {
            signing_key,
            public_key,
            path,
        })
    }

    pub fn signing_key(&self) -> &SigningKey {
        &self.signing_key
    }

    pub fn public_key(&self) -> [u8; 32] {
        self.public_key
    }

    pub fn fingerprint(&self) -> String {
        fingerprint(&self.public_key)
    }

    pub fn peer_id(&self) -> String {
        peer_id(&self.public_key)
    }

    pub fn path(&self) -> &Path {
        &self.path
    }
}

#[cfg(unix)]
fn restrict_permissions(path: &Path) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let permissions = fs::Permissions::from_mode(0o600);
    fs::set_permissions(path, permissions)
        .with_context(|| format!("设置身份文件权限失败: {}", path.display()))?;
    Ok(())
}

#[cfg(not(unix))]
fn restrict_permissions(_path: &Path) -> Result<()> {
    // Windows 上先用默认 ACL；后续接 DPAPI/受保护目录再收紧。
    Ok(())
}
