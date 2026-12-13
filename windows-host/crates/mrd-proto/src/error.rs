//! 协议层错误类型。
//!
//! 这里只表达「线协议/密码学/编解码」层面的失败，不包含任何平台错误。
//! Windows Host 的网络层、采集层、编码层应各自定义自己的错误并转换进来。

use thiserror::Error;

#[derive(Debug, Error)]
pub enum ProtocolError {
    #[error("JSON 编解码失败: {0}")]
    Json(#[from] serde_json::Error),

    #[error("base64 载荷非法: {0}")]
    Base64(#[from] base64::DecodeError),

    #[error("消息长度非法: {0}")]
    InvalidLength(u32),

    #[error("协议违规: {0}")]
    Protocol(&'static str),

    #[error("密码学操作失败")]
    Crypto,

    #[error("密钥材料非法")]
    InvalidKey,
}

pub type Result<T> = std::result::Result<T, ProtocolError>;
