//! Media Foundation HEVC 硬件编码器（NVENC / Quick Sync / AMF）。
//!
//! 走系统自带的硬件 MFT，不引入 FFmpeg 之类的运行时依赖：
//! - 输入 NV12（系统内存），输出 Annex B 码流，再整理成协议要的 4 字节长度前缀；
//! - 低延迟模式：无 B 帧、GOP 3 秒、CBR；
//! - 支持 `ForceKeyFrame`，供主控端丢帧后请求 IDR。
//!
//! 所有调用都在创建它的采集线程上进行（MFT 有线程亲和性）。

use std::mem::ManuallyDrop;
use std::ptr;

use windows::Win32::Media::MediaFoundation::*;
use windows::Win32::System::Com::{COINIT_MULTITHREADED, CoInitializeEx, CoTaskMemFree};
use windows::Win32::System::Variant::{VARIANT, VT_UI4};
use windows::core::{GUID, Interface};

use super::bitstream::normalize_access_unit;

/// 编码器配置。
#[derive(Debug, Clone, Copy)]
pub struct EncoderConfig {
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub bitrate_bps: u32,
    /// 关键帧间隔（秒）。
    pub keyframe_seconds: u32,
}

/// 一帧编码结果。
#[derive(Debug, Clone)]
pub struct VideoFrame {
    /// 4 字节长度前缀的 NAL。
    pub data: Vec<u8>,
    pub is_keyframe: bool,
    /// 关键帧带上参数集，新接入的主控端也能立刻解码。
    pub parameter_sets: Option<Vec<Vec<u8>>>,
}

pub struct MfHevcEncoder {
    transform: IMFTransform,
    codec_api: ICodecAPI,
    events: Option<IMFMediaEventGenerator>,
    config: EncoderConfig,
    provides_samples: bool,
    output_buffer_size: u32,
    async_mode: bool,
    need_input: bool,
    have_output: bool,
    pending_keyframe: bool,
    encoder_name: String,
    /// 最近一次从码流里看到的 VPS/SPS/PPS，供关键帧复用。
    parameter_sets: Option<Vec<Vec<u8>>>,
}

// MFT 只能在创建线程使用；`Send` 只为了让 handler 能整体搬到采集线程。
unsafe impl Send for MfHevcEncoder {}

impl MfHevcEncoder {
    pub fn new(config: EncoderConfig) -> anyhow::Result<Self> {
        if config.width % 2 != 0 || config.height % 2 != 0 {
            anyhow::bail!("NV12 要求偶数宽高，得到 {}x{}", config.width, config.height);
        }
        unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED).ok();
            mf_startup()?;
        }

        let (activate, encoder_name) = pick_encoder(&config)?;
        let activate_attributes: IMFAttributes = activate.cast()?;
        let _ = unsafe { activate_attributes.SetUINT32(&MF_LOW_LATENCY, 1) };

        let transform: IMFTransform = unsafe { activate.ActivateObject() }
            .map_err(|error| anyhow::anyhow!("激活编码器 {encoder_name} 失败：{error}"))?;

        // MF_TRANSFORM_ASYNC 只在实例化后的 MFT 属性里可靠；异步 MFT 必须在
        // 设置媒体类型之前解锁，否则 SetInputType 返回
        // MF_E_TRANSFORM_ASYNC_LOCKED（0xC00D6D77）。
        let transform_attributes = unsafe { transform.GetAttributes() }
            .map_err(|error| anyhow::anyhow!("读取编码器属性失败：{error}"))?;
        let async_mode =
            unsafe { transform_attributes.GetUINT32(&MF_TRANSFORM_ASYNC) }.unwrap_or(0) != 0;
        if async_mode {
            unsafe { transform_attributes.SetUINT32(&MF_TRANSFORM_ASYNC_UNLOCK, 1) }
                .map_err(|error| anyhow::anyhow!("解锁异步编码器失败：{error}"))?;
        }
        let _ = unsafe { transform_attributes.SetUINT32(&MF_LOW_LATENCY, 1) };

        let input_type = create_media_type(&config, &MFVideoFormat_NV12)?;
        let output_type = create_media_type(&config, &MFVideoFormat_HEVC)?;
        unsafe {
            output_type.SetUINT32(&MF_MT_AVG_BITRATE, config.bitrate_bps)?;
        }

        // 编码器通常要求先设输入再设输出；个别 MFT 相反，失败后交换重试。
        let negotiated = unsafe { transform.SetInputType(0, &input_type, 0) }
            .and_then(|()| unsafe { transform.SetOutputType(0, &output_type, 0) });
        if let Err(error) = negotiated {
            unsafe { transform.SetOutputType(0, &output_type, 0) }
                .and_then(|()| unsafe { transform.SetInputType(0, &input_type, 0) })
                .map_err(|second| {
                    anyhow::anyhow!(
                        "编码器 {encoder_name} 协商 {}x{} 媒体类型失败：{error} / {second}",
                        config.width,
                        config.height
                    )
                })?;
        }

        let codec_api: ICodecAPI = transform.cast()?;
        configure_codec(&codec_api, &config);

        let events = if async_mode {
            Some(transform.cast::<IMFMediaEventGenerator>()?)
        } else {
            None
        };

        let stream_info = unsafe { transform.GetOutputStreamInfo(0) }?;
        let provides_samples =
            stream_info.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES.0 as u32 != 0;
        let output_buffer_size = if stream_info.cbSize > 0 {
            stream_info.cbSize
        } else {
            config.width * config.height * 2
        };

        unsafe {
            transform.ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)?;
            transform.ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)?;
        }

        let mut encoder = Self {
            transform,
            codec_api,
            events,
            config,
            provides_samples,
            output_buffer_size,
            async_mode,
            need_input: !async_mode,
            have_output: !async_mode,
            pending_keyframe: false,
            encoder_name,
            parameter_sets: None,
        };
        encoder.wait_first_need_input();
        tracing::info!(
            encoder = %encoder.encoder_name,
            width = config.width,
            height = config.height,
            fps = config.fps,
            bitrate_mbps = config.bitrate_bps / 1_000_000,
            async_mode,
            provides_samples,
            "HEVC 硬件编码器已就绪"
        );
        Ok(encoder)
    }

    pub fn config(&self) -> EncoderConfig {
        self.config
    }

    /// 请求下一帧编码成 IDR。
    pub fn request_keyframe(&mut self) {
        self.pending_keyframe = true;
    }

    /// 送入一帧 NV12，返回本次产出的码流（0 或 1 帧，低延迟下通常 1 帧）。
    pub fn encode(
        &mut self,
        nv12: &[u8],
        _timestamp_100ns: i64,
    ) -> anyhow::Result<Vec<VideoFrame>> {
        self.pump_events()?;

        if self.async_mode && !self.need_input {
            // 编码器还没准备好接收，本帧直接丢弃；下一次采集再试。
            return Ok(Vec::new());
        }

        if self.pending_keyframe {
            self.force_keyframe();
            self.pending_keyframe = false;
        }

        let expected = (self.config.width * self.config.height * 3 / 2) as usize;
        if nv12.len() < expected {
            anyhow::bail!("NV12 缓冲区太小：{} < {}", nv12.len(), expected);
        }

        let sample = self.create_input_sample(&nv12[..expected])?;
        unsafe {
            self.transform.ProcessInput(0, &sample, 0)?;
        }
        self.need_input = false;
        self.have_output = !self.async_mode;

        // 异步 MFT 的 HaveOutput 事件通常几毫秒内就到；等一小会儿能避免
        // 「本帧的码流下一帧才取走」这种固定多一帧的延迟。
        if self.async_mode {
            for _ in 0..20 {
                self.pump_events()?;
                if self.have_output {
                    break;
                }
                std::thread::sleep(std::time::Duration::from_millis(1));
            }
        }
        self.drain_output()
    }

    /// 编码器参数变化（分辨率/码率）时只能重建。
    fn create_input_sample(&self, nv12: &[u8]) -> anyhow::Result<IMFSample> {
        unsafe {
            let buffer = MFCreateMemoryBuffer(nv12.len() as u32)?;
            let mut data: *mut u8 = ptr::null_mut();
            let mut max_len = 0u32;
            buffer.Lock(&mut data, Some(&mut max_len), None)?;
            if data.is_null() || (max_len as usize) < nv12.len() {
                let _ = buffer.Unlock();
                anyhow::bail!("MF 输入缓冲区映射失败");
            }
            ptr::copy_nonoverlapping(nv12.as_ptr(), data, nv12.len());
            buffer.Unlock()?;
            buffer.SetCurrentLength(nv12.len() as u32)?;

            let sample = MFCreateSample()?;
            sample.AddBuffer(&buffer)?;
            sample.SetSampleTime((crate::clock::now_micros() as i64) * 10)?;
            let duration = 10_000_000i64 / self.config.fps.max(1) as i64;
            sample.SetSampleDuration(duration)?;
            Ok(sample)
        }
    }

    fn pump_events(&mut self) -> anyhow::Result<()> {
        let Some(events) = self.events.as_ref() else {
            return Ok(());
        };
        loop {
            let event = match unsafe { events.GetEvent(MF_EVENT_FLAG_NO_WAIT) } {
                Ok(event) => event,
                Err(error) if error.code() == MF_E_NO_EVENTS_AVAILABLE => break,
                Err(error) => return Err(error.into()),
            };
            let event_type = unsafe { event.GetType() }?;
            if event_type == METransformNeedInput.0 as u32 {
                self.need_input = true;
            } else if event_type == METransformHaveOutput.0 as u32 {
                self.have_output = true;
            }
        }
        Ok(())
    }

    /// 启动后等第一个 NeedInput；最多等 ~40ms，等不到就先丢帧。
    fn wait_first_need_input(&mut self) {
        if !self.async_mode {
            return;
        }
        for _ in 0..20 {
            if self.pump_events().is_ok() && self.need_input {
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
        tracing::warn!("编码器没有在启动阶段发出 NeedInput，首帧可能被丢弃");
    }

    fn drain_output(&mut self) -> anyhow::Result<Vec<VideoFrame>> {
        let mut frames = Vec::new();
        loop {
            if self.async_mode && !self.have_output {
                break;
            }

            let mut output = MFT_OUTPUT_DATA_BUFFER {
                dwStreamID: 0,
                pSample: ManuallyDrop::new(None),
                dwStatus: 0,
                pEvents: ManuallyDrop::new(None),
            };
            if !self.provides_samples {
                let size = self.output_buffer_size;
                let sample = unsafe {
                    let buffer = MFCreateMemoryBuffer(size)?;
                    let sample = MFCreateSample()?;
                    sample.AddBuffer(&buffer)?;
                    sample
                };
                output.pSample = ManuallyDrop::new(Some(sample));
            }

            let mut status = 0u32;
            let result = unsafe {
                self.transform
                    .ProcessOutput(0, std::slice::from_mut(&mut output), &mut status)
            };
            let sample = unsafe { ManuallyDrop::take(&mut output.pSample) };
            unsafe { ManuallyDrop::drop(&mut output.pEvents) };

            match result {
                Ok(()) => {
                    self.have_output = false;
                    if let Some(sample) = sample {
                        if let Some(frame) = self.parse_sample(&sample)? {
                            frames.push(frame);
                        }
                    }
                }
                Err(error) if error.code() == MF_E_TRANSFORM_NEED_MORE_INPUT => break,
                Err(error) if error.code() == MF_E_TRANSFORM_STREAM_CHANGE => {
                    anyhow::bail!("编码器报告输出格式变化，需要重建");
                }
                Err(error) => return Err(error.into()),
            }
        }
        Ok(frames)
    }

    fn parse_sample(&mut self, sample: &IMFSample) -> anyhow::Result<Option<VideoFrame>> {
        let buffer = unsafe { sample.ConvertToContiguousBuffer()? };
        let mut data: *mut u8 = ptr::null_mut();
        let mut length = 0u32;
        unsafe { buffer.Lock(&mut data, None, Some(&mut length))? };
        if data.is_null() || length == 0 {
            let _ = unsafe { buffer.Unlock() };
            return Ok(None);
        }
        let bitstream = unsafe { std::slice::from_raw_parts(data, length as usize) };
        let unit = normalize_access_unit(bitstream);
        unsafe { buffer.Unlock()? };

        if !unit.parameter_sets.is_empty() {
            let mut sets = unit.parameter_sets;
            // 线协议约定 config 包顺序是 VPS、SPS、PPS。
            sets.sort_by_key(|nal| (nal[0] >> 1) & 0x3F);
            self.parameter_sets = Some(sets);
        }
        if unit.data.is_empty() {
            // 只有参数集的输出样本不是一帧，丢掉但保留缓存。
            return Ok(None);
        }
        let parameter_sets = if unit.is_keyframe {
            self.parameter_sets.clone()
        } else {
            None
        };
        Ok(Some(VideoFrame {
            data: unit.data,
            is_keyframe: unit.is_keyframe,
            parameter_sets,
        }))
    }

    fn force_keyframe(&mut self) {
        let value = variant_u32(1);
        let _ = unsafe {
            self.codec_api
                .SetValue(&CODECAPI_AVEncVideoForceKeyFrame, &value)
        };
    }
}

impl Drop for MfHevcEncoder {
    fn drop(&mut self) {
        unsafe {
            let _ = self
                .transform
                .ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
            let _ = self.transform.ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
        }
    }
}

fn mf_startup() -> anyhow::Result<()> {
    use std::sync::OnceLock;
    static STARTED: OnceLock<Result<(), String>> = OnceLock::new();
    STARTED
        .get_or_init(|| unsafe { MFStartup(MF_VERSION, MFSTARTUP_LITE) }.map_err(|e| e.to_string()))
        .clone()
        .map_err(|e| anyhow::anyhow!("MFStartup 失败：{e}"))
}

fn create_media_type(config: &EncoderConfig, subtype: &GUID) -> anyhow::Result<IMFMediaType> {
    unsafe {
        let media_type = MFCreateMediaType()?;
        media_type.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
        media_type.SetGUID(&MF_MT_SUBTYPE, subtype)?;
        // MF 的打包约定：高 32 位是宽 / 分子，低 32 位是高 / 分母。
        media_type.SetUINT64(
            &MF_MT_FRAME_SIZE,
            ((config.width as u64) << 32) | config.height as u64,
        )?;
        media_type.SetUINT64(&MF_MT_FRAME_RATE, ((config.fps as u64) << 32) | 1)?;
        media_type.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, (1u64 << 32) | 1)?;
        media_type.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
        media_type.SetUINT32(&MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709.0 as u32)?;
        media_type.SetUINT32(&MF_MT_VIDEO_PRIMARIES, MFVideoPrimaries_BT709.0 as u32)?;
        media_type.SetUINT32(&MF_MT_TRANSFER_FUNCTION, MFVideoTransFunc_709.0 as u32)?;
        media_type.SetUINT32(&MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235.0 as u32)?;
        media_type.SetUINT32(&MF_MT_ALL_SAMPLES_INDEPENDENT, 1)?;
        Ok(media_type)
    }
}

fn configure_codec(api: &ICodecAPI, config: &EncoderConfig) {
    // CBR 让局域网带宽可预期；低延迟 + 无 B 帧是实时串流的前提。
    set_codec_u32(
        api,
        &CODECAPI_AVEncCommonRateControlMode,
        eAVEncCommonRateControlMode_CBR.0 as u32,
    );
    set_codec_u32(api, &CODECAPI_AVEncCommonMeanBitRate, config.bitrate_bps);
    set_codec_u32(api, &CODECAPI_AVEncCommonLowLatency, 1);
    set_codec_u32(api, &CODECAPI_AVEncMPVDefaultBPictureCount, 0);
    set_codec_u32(
        api,
        &CODECAPI_AVEncMPVGOPSize,
        config.fps.saturating_mul(config.keyframe_seconds.max(1)),
    );
    // 只保留一个参考帧，减少延迟与码率抖动。
    set_codec_u32(api, &CODECAPI_AVEncVideoMaxNumRefFrame, 1);
}

fn set_codec_u32(api: &ICodecAPI, guid: &GUID, value: u32) {
    if unsafe { api.IsSupported(guid) }.is_err() {
        return;
    }
    let variant = variant_u32(value);
    if let Err(error) = unsafe { api.SetValue(guid, &variant) } {
        tracing::debug!(%error, "编码器不支持参数 {:?}", guid);
    }
}

fn variant_u32(value: u32) -> VARIANT {
    let mut variant = VARIANT::default();
    unsafe {
        let inner = &mut *variant.Anonymous.Anonymous;
        inner.vt = VT_UI4;
        inner.Anonymous.ulVal = value;
    }
    variant
}

/// 枚举 HEVC 硬件编码器，优先 NVIDIA，其次 Intel，再 AMD。
fn pick_encoder(config: &EncoderConfig) -> anyhow::Result<(IMFActivate, String)> {
    let input_info = MFT_REGISTER_TYPE_INFO {
        guidMajorType: MFMediaType_Video,
        guidSubtype: MFVideoFormat_NV12,
    };
    let output_info = MFT_REGISTER_TYPE_INFO {
        guidMajorType: MFMediaType_Video,
        guidSubtype: MFVideoFormat_HEVC,
    };

    let mut activates: *mut Option<IMFActivate> = ptr::null_mut();
    let mut count = 0u32;
    unsafe {
        MFTEnumEx(
            MFT_CATEGORY_VIDEO_ENCODER,
            MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER,
            Some(&input_info),
            Some(&output_info),
            &mut activates,
            &mut count,
        )?;
    }
    if count == 0 || activates.is_null() {
        anyhow::bail!(
            "没有找到 HEVC 硬件编码器（{}x{}）。请确认显卡驱动已安装 NVENC/QSV/AMF。",
            config.width,
            config.height
        );
    }

    let entries = unsafe { std::slice::from_raw_parts(activates, count as usize) };
    let mut best: Option<(usize, i32, String)> = None;
    for (index, entry) in entries.iter().enumerate() {
        let Some(activate) = entry.as_ref() else {
            continue;
        };
        let name = friendly_name(activate).unwrap_or_else(|| format!("HEVC MFT #{index}"));
        let score = encoder_score(&name);
        if best
            .as_ref()
            .is_none_or(|(_, best_score, _)| score > *best_score)
        {
            best = Some((index, score, name));
        }
    }

    let (index, _, name) = best.ok_or_else(|| anyhow::anyhow!("没有可用的 HEVC 编码器"))?;
    let chosen = entries[index]
        .clone()
        .ok_or_else(|| anyhow::anyhow!("HEVC 编码器激活对象为空"))?;

    // 释放枚举结果：每个 activate 引用 + CoTaskMem 数组本身。
    for entry in entries {
        unsafe {
            let _ = std::ptr::read(entry);
        }
    }
    unsafe { CoTaskMemFree(Some(activates as *const core::ffi::c_void)) };

    Ok((chosen, name))
}

fn encoder_score(name: &str) -> i32 {
    let lower = name.to_ascii_lowercase();
    if lower.contains("nvidia") || lower.contains("nvenc") {
        3
    } else if lower.contains("intel") || lower.contains("quick sync") || lower.contains("qsv") {
        2
    } else if lower.contains("amd") || lower.contains("amf") {
        1
    } else {
        0
    }
}

fn friendly_name(activate: &IMFActivate) -> Option<String> {
    unsafe {
        let length = activate
            .GetStringLength(&MFT_FRIENDLY_NAME_Attribute)
            .ok()?;
        let mut buffer = vec![0u16; length as usize + 1];
        activate
            .GetString(&MFT_FRIENDLY_NAME_Attribute, &mut buffer, None)
            .ok()?;
        let end = buffer.iter().position(|&c| c == 0).unwrap_or(buffer.len());
        Some(String::from_utf16_lossy(&buffer[..end]))
    }
}
