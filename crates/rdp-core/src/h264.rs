use std::sync::RwLock;

pub use ironrdp_egfx::decode::{
    DecodedFrame, DecoderError, DecoderResult, H264Decoder, OpenH264Decoder, Yuv420Frame,
};

use crate::types::BandwidthMode;

pub type H264DecoderFactory = fn(BandwidthMode) -> Option<Box<dyn H264Decoder>>;

static PLATFORM_H264_FACTORY: RwLock<Option<H264DecoderFactory>> = RwLock::new(None);

/// Registers a platform-provided H.264 decoder factory used before falling back to software decode.
pub fn set_h264_decoder_factory(factory: H264DecoderFactory) {
    let mut slot = PLATFORM_H264_FACTORY
        .write()
        .unwrap_or_else(|e| e.into_inner());
    *slot = Some(factory);
}

/// Attempts to instantiate a platform-provided H.264 decoder for the requested bandwidth mode.
pub fn create_platform_h264_decoder(
    bandwidth_mode: BandwidthMode,
) -> Option<Box<dyn H264Decoder>> {
    let factory = *PLATFORM_H264_FACTORY
        .read()
        .unwrap_or_else(|e| e.into_inner());
    factory?(bandwidth_mode)
}

/// Creates a bundled software OpenH264 decoder behind the `H264Decoder` trait object.
pub fn create_software_h264_decoder() -> DecoderResult<Box<dyn H264Decoder>> {
    OpenH264Decoder::new().map(|decoder| Box::new(decoder) as Box<dyn H264Decoder>)
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use super::*;

    static FACTORY_TEST_LOCK: Mutex<()> = Mutex::new(());

    struct RestoreFactory(Option<H264DecoderFactory>);

    impl Drop for RestoreFactory {
        fn drop(&mut self) {
            let mut slot = PLATFORM_H264_FACTORY
                .write()
                .unwrap_or_else(|e| e.into_inner());
            *slot = self.0;
        }
    }

    struct DummyH264Decoder;

    impl H264Decoder for DummyH264Decoder {
        fn decode(&mut self, _data: &[u8]) -> DecoderResult<DecodedFrame> {
            Err(DecoderError::msg("dummy decoder"))
        }
    }

    fn dummy_factory(mode: BandwidthMode) -> Option<Box<dyn H264Decoder>> {
        match mode {
            BandwidthMode::HighQuality => None,
            BandwidthMode::Balanced | BandwidthMode::LowBandwidth => {
                Some(Box::new(DummyH264Decoder))
            }
        }
    }

    #[test]
    fn software_h264_decoder_initializes() {
        let decoder = create_software_h264_decoder();
        assert!(decoder.is_ok(), "bundled OpenH264 decoder must initialize");
        assert!(decoder.unwrap().supports_yuv420());
    }

    #[test]
    fn platform_factory_registration_and_dispatch() {
        let _guard = FACTORY_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let previous = *PLATFORM_H264_FACTORY
            .read()
            .unwrap_or_else(|e| e.into_inner());
        let _restore = RestoreFactory(previous);

        set_h264_decoder_factory(dummy_factory);

        let balanced = create_platform_h264_decoder(BandwidthMode::Balanced);
        assert!(balanced.is_some());
        assert!(!balanced.unwrap().supports_yuv420());

        assert!(create_platform_h264_decoder(BandwidthMode::LowBandwidth).is_some());
        assert!(create_platform_h264_decoder(BandwidthMode::HighQuality).is_none());
    }
}
