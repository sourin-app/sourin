const PACKET_SIZE: usize = 188;
const AVC: u8 = 0x1b;
const HEVC: u8 = 0x24;
const MAX_DIMENSION: u32 = 16_384;

pub(crate) fn height(bytes: &[u8]) -> Option<u32> {
    dimensions(bytes).map(|(w, h)| crate::media_resolution::effective_height(w, h))
}

fn is_valid_ts_header(bytes: &[u8], offset: usize) -> bool {
    bytes
        .get(offset..offset + 4)
        .is_some_and(|h| h[0] == 0x47 && h[1] & 0x80 == 0 && h[3] & 0xc0 == 0)
}

fn find_ts_sync(window: &[u8]) -> Option<usize> {
    if window.len() < PACKET_SIZE {
        return None;
    }
    if is_valid_ts_header(window, 0)
        && (window.len() < PACKET_SIZE * 2 || is_valid_ts_header(window, PACKET_SIZE))
    {
        return Some(0);
    }
    let max_scan = window.len().saturating_sub(PACKET_SIZE * 2).min(2048);
    for offset in 0..=max_scan {
        if !is_valid_ts_header(window, offset) || !is_valid_ts_header(window, offset + PACKET_SIZE) {
            continue;
        }
        if offset + PACKET_SIZE * 2 + 4 <= window.len()
            && !is_valid_ts_header(window, offset + PACKET_SIZE * 2)
        {
            continue;
        }
        return Some(offset);
    }
    None
}

pub(crate) fn dimensions(bytes: &[u8]) -> Option<(u32, u32)> {
    let window = &bytes[..bytes.len().min(64 * 1024)];
    let sync = find_ts_sync(window)?;
    let mut program = None;
    let mut video = None;
    let mut pes = Vec::new();
    let mut expected = None;
    for packet in window[sync..].chunks_exact(PACKET_SIZE) {
        if packet[0] != 0x47 || packet[1] & 0x80 != 0 || packet[3] & 0xc0 != 0 {
            return None;
        }
        let pid = u16::from_be_bytes([packet[1], packet[2]]) & 0x1fff;
        let start = packet[1] & 0x40 != 0;
        let payload = match (packet[3] >> 4) & 3 {
            1 => &packet[4..],
            2 => continue,
            3 => packet.get(5 + packet[4] as usize..)?,
            _ => return None,
        };
        if pid == 0 && start && program.is_none() {
            let pat = section(payload, 0)?;
            let entries = pat.get(8..)?.chunks_exact(4);
            if !entries.remainder().is_empty() {
                return None;
            }
            let mut entries = entries.filter(|e| e[..2] != [0, 0]);
            let entry = entries.next()?;
            if entries.next().is_some() {
                return None;
            }
            program = Some(([entry[0], entry[1]], stream_pid(entry, 2)?));
            continue;
        }
        let Some((number, pmt_pid)) = program else {
            continue;
        };
        if pid == pmt_pid && start && video.is_none() {
            let pmt = section(payload, 2)?;
            if pmt.get(3..5)? != number {
                return None;
            }
            let mut streams = pmt.get(12 + length(pmt, 10)?..)?;
            while !streams.is_empty() {
                if matches!(streams[0], AVC | HEVC) {
                    if video.is_some() {
                        return None;
                    }
                    video = Some((stream_pid(streams, 1)?, streams[0]));
                }
                streams = streams.get(5 + length(streams, 3)?..)?;
            }
            continue;
        }
        let Some((video_pid, codec)) = video else {
            continue;
        };
        if pid != video_pid || (!start && expected.is_none()) {
            continue;
        }
        let counter = packet[3] & 15;
        if start {
            if let Some(value) = pes_dimensions(&pes, codec) {
                return Some(value);
            }
            pes.clear();
        } else if expected != Some(counter) {
            return None;
        }
        expected = Some((counter + 1) & 15);
        pes.extend_from_slice(payload);
    }
    pes_dimensions(&pes, video?.1)
}

fn stream_pid(bytes: &[u8], offset: usize) -> Option<u16> {
    let pid = u16::from_be_bytes([*bytes.get(offset)?, *bytes.get(offset + 1)?]) & 0x1fff;
    (0x10..0x1fff).contains(&pid).then_some(pid)
}

fn length(bytes: &[u8], offset: usize) -> Option<usize> {
    Some((u16::from_be_bytes([*bytes.get(offset)?, *bytes.get(offset + 1)?]) & 0xfff) as usize)
}

fn section(payload: &[u8], table: u8) -> Option<&[u8]> {
    let bytes = payload.get(1 + *payload.first()? as usize..)?;
    let bytes = bytes.get(..3 + length(bytes, 1)?)?;
    if bytes[0] != table || bytes[1] & 0xf0 != 0xb0 || bytes.get(5)? & 1 == 0 || bytes.get(6..8)? != [0, 0] {
        return None;
    }
    bytes.get(..bytes.len() - 4)
}

fn pes_dimensions(pes: &[u8], codec: u8) -> Option<(u32, u32)> {
    if !pes.starts_with(&[0, 0, 1]) || pes.get(3)? & 0xf0 != 0xe0 || pes.get(6)? & 0xf0 != 0x80 {
        return None;
    }
    let size = u16::from_be_bytes([pes[4], pes[5]]) as usize;
    let end = if size == 0 { pes.len() } else { pes.len().min(6 + size) };
    let payload = pes.get(9 + *pes.get(8)? as usize..end)?;
    let mut start = None;
    // The last NAL may end at the HTTP range limit, so require a closing start code.
    for (i, bytes) in payload.windows(3).enumerate() {
        if bytes != [0, 0, 1] {
            continue;
        }
        if let Some(offset) = start {
            let nal = &payload[offset..i];
            match codec {
                AVC if matches!(nal.first(), Some(0x27 | 0x47 | 0x67)) => {
                    return avc_dimensions(Bits::new(&nal[1..])?);
                }
                HEVC if nal.starts_with(&[0x42, 1]) => {
                    return hevc_dimensions(Bits::new(&nal[2..])?);
                }
                _ => {}
            }
        }
        start = Some(i + 3);
    }
    None
}

struct Bits {
    data: Vec<u8>,
    pos: usize,
    end: usize,
}

impl Bits {
    fn new(nal: &[u8]) -> Option<Self> {
        let end = nal.iter().rposition(|&byte| byte != 0)? + 1;
        if end > 4096 {
            return None;
        }
        let mut data = Vec::with_capacity(end);
        let mut zeros = 0;
        for (i, &byte) in nal[..end].iter().enumerate() {
            if zeros == 2 && byte == 3 {
                if i + 1 == end || nal[i + 1] > 3 {
                    return None;
                }
                zeros = 0;
                continue;
            }
            if zeros == 2 && byte < 3 {
                return None;
            }
            zeros = if byte == 0 { zeros + 1 } else { 0 };
            data.push(byte);
        }
        let end = data.len() * 8 - data.last()?.trailing_zeros() as usize - 1;
        Some(Self { data, pos: 0, end })
    }

    fn skip(&mut self, count: usize) -> Option<()> {
        self.pos += count;
        (self.pos <= self.end).then_some(())
    }

    fn read(&mut self, count: usize) -> Option<u32> {
        let start = self.pos;
        self.skip(count)?;
        let mut value = 0;
        for i in start..self.pos {
            value = (value << 1) | u32::from((self.data[i / 8] >> (7 - i % 8)) & 1);
        }
        Some(value)
    }

    fn ue(&mut self, max: u32) -> Option<u32> {
        let mut zeros = 0;
        while self.read(1)? == 0 {
            zeros += 1;
            if zeros > 31 {
                return None;
            }
        }
        let value = (1u32 << zeros) - 1 + self.read(zeros)?;
        (value <= max).then_some(value)
    }

    fn cropped_dimensions(&mut self, width: u32, height: u32, chroma: u32, fields: u32) -> Option<(u32, u32)> {
        if !(1..=MAX_DIMENSION).contains(&width) || !(1..=MAX_DIMENSION).contains(&height) {
            return None;
        }
        if self.read(1)? == 0 {
            return Some((width, height));
        }
        let unit_x = if matches!(chroma, 1 | 2) { 2 } else { 1 };
        let unit_y = if chroma == 1 { 2 } else { 1 } * fields;
        let horizontal = (self.ue(width)? + self.ue(width)?) * unit_x;
        let vertical = (self.ue(height)? + self.ue(height)?) * unit_y;
        if horizontal >= width || vertical >= height {
            return None;
        }
        Some((width - horizontal, height - vertical))
    }
}

fn avc_dimensions(mut bits: Bits) -> Option<(u32, u32)> {
    let profile = bits.read(8)?;
    if bits.read(8)? & 3 != 0 || bits.read(8)? == 0 {
        return None;
    }
    bits.ue(31)?;
    let chroma = match profile {
        66 | 77 | 88 => 1,
        44 | 83 | 86 | 100 | 110 | 118 | 122 | 128 | 134 | 135 | 138 | 139 | 144 | 244 => {
            let chroma = bits.ue(3)?;
            if chroma == 3 {
                bits.skip(1)?;
            }
            bits.ue(6)?;
            bits.ue(6)?;
            bits.skip(1)?;
            if bits.read(1)? != 0 {
                skip_scaling_lists(&mut bits, if chroma == 3 { 12 } else { 8 })?;
            }
            chroma
        }
        _ => return None,
    };
    bits.ue(12)?;
    match bits.ue(2)? {
        0 => {
            bits.ue(12)?;
        }
        1 => {
            bits.skip(1)?;
            bits.ue(u32::MAX)?;
            bits.ue(u32::MAX)?;
            for _ in 0..bits.ue(255)? {
                bits.ue(u32::MAX)?;
            }
        }
        _ => {}
    }
    bits.ue(16)?;
    bits.skip(1)?;
    let width = (bits.ue(1023)? + 1) * 16;
    let rows = bits.ue(1023)? + 1;
    let fields = 2 - bits.read(1)?;
    bits.skip(fields as usize)?;
    let dims = bits.cropped_dimensions(width, rows * 16 * fields, chroma, fields)?;
    bits.skip(1)?;
    Some(dims)
}

fn skip_scaling_lists(bits: &mut Bits, count: usize) -> Option<()> {
    for i in 0..count {
        if bits.read(1)? == 0 {
            continue;
        }
        let mut scale = 8i32;
        for _ in 0..if i < 6 { 16 } else { 64 } {
            let code = bits.ue(256)? as i32;
            let delta = if code % 2 == 0 { -code / 2 } else { (code + 1) / 2 };
            scale = (scale + delta).rem_euclid(256);
            if scale == 0 {
                break;
            }
        }
    }
    Some(())
}

fn hevc_dimensions(mut bits: Bits) -> Option<(u32, u32)> {
    bits.skip(4)?;
    let layers = bits.read(3)? as usize;
    if layers > 6 || bits.read(1)? == 0 && layers == 0 {
        return None;
    }
    bits.skip(96)?;
    if layers > 0 {
        let mut extra = 0;
        for _ in 0..layers {
            extra += bits.read(1)? as usize * 88 + bits.read(1)? as usize * 8;
        }
        bits.skip(2 * (8 - layers) + extra)?;
    }
    bits.ue(15)?;
    let chroma = bits.ue(3)?;
    if chroma == 3 {
        bits.skip(1)?;
    }
    let width = bits.ue(MAX_DIMENSION)?;
    let height = bits.ue(MAX_DIMENSION)?;
    let dims = bits.cropped_dimensions(width, height, chroma, 1)?;
    bits.ue(8)?;
    bits.ue(8)?;
    bits.ue(12)?;
    Some(dims)
}

#[cfg(test)]
pub(crate) fn sample_ts() -> Vec<u8> {
    // First three packets of img_bipbop_adv_example_ts/v9/fileSequence0.ts.
    let mut bytes = b"\x47\x40\x00\x10\x00\x00\xb0\x0d\x00\x01\xc1\x00\x00\x00\x01\xe1\
                      \x00\xe8\xf9\x5e\x7d".to_vec();
    bytes.resize(PACKET_SIZE, 0xff);
    bytes.extend_from_slice(
        b"\x47\x41\x00\x10\x00\x02\xb0\x12\x00\x01\xc1\x00\x00\xe1\x01\xf0\
          \x00\x1b\xe1\x01\xf0\x00\x4f\xc4\x3d\x1b",
    );
    bytes.resize(2 * PACKET_SIZE, 0xff);
    bytes.extend_from_slice(
        b"\x47\x41\x01\x30\x07\x10\x00\x06\xdd\xb6\xfe\x46\x00\x00\x01\xe0\
          \x00\x00\x84\xc0\x0a\x31\x00\x37\x82\xf9\x11\x00\x37\x77\x41\x00\
          \x00\x01\x09\x10\x00\x00\x00\x01\x27\x64\x00\x2a\xac\x24\x8c\x07\
          \x80\x22\x7e\x5c\x04\x40\x00\x00\x03\x00\x40\x00\x00\x1e\x38\x18\
          \x00\x07\x70\x4c\x00\x03\xb8\x27\xbd\xee\x03\xe1\x10\x8a\x70\x00\
          \x00\x00\x01\x28\xde\xbc\xb0\x00\x00\x01\x06\x00\x07\x81\x3c\x68\
          \x00\x23\x28\x40\x80\x00\x00\x01\x06\x01\x07\x00\x00\x03\x00\x00\
          \x03\x00\x02\x04\x80\x00\x00\x01\x06\x04\x29\xb5\x00\x31\x47\x41\
          \x39\x34\x03\xca\xff\xfc\x80\x80\xfa\x00\x00\xfa\x00\x00\xfa\x00\
          \x00\xfa\x00\x00\xfa\x00\x00\xfa\x00\x00\xfa\x00\x00\xfa\x00\x00\
          \xfa\x00\x00\xff\x80\x00\x00\x01\x06\x05\x48\x8f\xbb\x6c\x74\x7c\
          \x3e\x4f\x78\x9f\x07\x8c\xb3\x5d\x3c\x17\x7e\x45",
    );
    bytes
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn avc_transport_stream_reports_display_height() {
        let sample = sample_ts();
        assert_eq!(sample.len(), 3 * PACKET_SIZE);
        assert_eq!(dimensions(&sample), Some((1920, 1080)));
        assert_eq!(height(&sample), Some(1080));
        for end in 0..sample.len() {
            assert_eq!(height(&sample[..end]), None);
        }
        assert_eq!(height(&sample[PACKET_SIZE..]), None);
    }

    #[test]
    fn rejects_damaged_transport_and_incomplete_parameter_sets() {
        let video = 2 * PACKET_SIZE;
        for (index, value) in [(video + 3, 0xb0), (video + 4, 255), (video + 40, 0x07),
                               (video + 57, 4), (video + 17, 60), (video + 2, 2)] {
            let mut sample = sample_ts();
            sample[index] = value;
            assert_eq!(height(&sample), None, "byte {index}");
        }
    }

    #[test]
    fn hevc_conformance_window_removes_padding() {
        // SPS from bipbop_adv_example_hevc/v10/main.mp4 (416x234).
        let sps = b"\x42\x01\x01\x02\x20\x00\x00\x03\x00\xb0\x00\x00\x03\x00\x00\x03\
                    \x00\x7b\xa0\x0d\x08\x0f\x1f\x23\x67\x18\xb9\x24\x48\x85\x38\x88\
                    \x89\x2c\xf2\x4a\x69\x27\x2c\x91\x24\x92\x2d\xc9\x1a\xa4\x8f\xca\
                    \x22\x3f\xf0\x00\x10\x00\x16\xa0\x20\x20\x20\x10";
        assert_eq!(hevc_dimensions(Bits::new(&sps[2..]).unwrap()), Some((416, 234)));
        assert_eq!(hevc_dimensions(Bits::new(&sps[2..22]).unwrap()), None);
    }

    #[test]
    fn widescreen_hevc_sps_preserves_width_for_4k_tier() {
        struct BitWriter {
            bits: Vec<u8>,
        }
        impl BitWriter {
            fn push_bits(&mut self, value: u32, count: usize) {
                for shift in (0..count).rev() {
                    self.bits.push(((value >> shift) & 1) as u8);
                }
            }
            fn push_ue(&mut self, value: u32) {
                let code = value + 1;
                let leading_zeros = (31 - code.leading_zeros()) as usize;
                self.push_bits(0, leading_zeros);
                self.push_bits(code, leading_zeros + 1);
            }
            fn finish_rbsp(mut self) -> Vec<u8> {
                self.push_bits(1, 1);
                while self.bits.len() % 8 != 0 {
                    self.bits.push(0);
                }
                let mut out = Vec::with_capacity(self.bits.len() / 8);
                for chunk in self.bits.chunks_exact(8) {
                    let mut byte = 0u8;
                    for &b in chunk {
                        byte = (byte << 1) | b;
                    }
                    out.push(byte);
                }
                let mut escaped = Vec::with_capacity(out.len() + 8);
                let mut zeros = 0usize;
                for byte in out {
                    if zeros == 2 && byte <= 3 {
                        escaped.push(3);
                        zeros = 0;
                    }
                    zeros = if byte == 0 { zeros + 1 } else { 0 };
                    escaped.push(byte);
                }
                escaped
            }
        }
        let mut w = BitWriter { bits: Vec::new() };
        w.push_bits(0, 4); // sps_video_parameter_set_id
        w.push_bits(0, 3); // sps_max_sub_layers_minus1
        w.push_bits(1, 1); // sps_temporal_id_nesting_flag
        for _ in 0..12 {
            w.push_bits(0, 8); // profile_tier_level (96 bits)
        }
        w.push_ue(0); // sps_seq_parameter_set_id
        w.push_ue(1); // chroma_format_idc (4:2:0)
        w.push_ue(3840); // pic_width_in_luma_samples
        w.push_ue(1600); // pic_height_in_luma_samples
        w.push_bits(0, 1); // conformance_window_flag
        w.push_ue(0); // bit_depth_luma_minus8
        w.push_ue(0); // bit_depth_chroma_minus8
        w.push_ue(4); // log2_max_pic_order_cnt_lsb_minus4
        let sps_rbsp = w.finish_rbsp();
        let dims = hevc_dimensions(Bits::new(&sps_rbsp).unwrap()).unwrap();
        assert_eq!(dims, (3840, 1600));
        assert_eq!(crate::media_resolution::effective_height(dims.0, dims.1), 2160);
    }

    #[test]
    fn resyncs_past_leading_prefix_or_corrupted_first_packet() {
        let mut with_prefix = vec![0x89, b'P', b'N', b'G', 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3, 4];
        with_prefix.extend_from_slice(&sample_ts());
        assert_eq!(dimensions(&with_prefix), Some((1920, 1080)));

        let mut leading_bad_pkt = vec![0xaa; PACKET_SIZE];
        leading_bad_pkt.extend_from_slice(&sample_ts());
        assert_eq!(dimensions(&leading_bad_pkt), Some((1920, 1080)));

        assert_eq!(dimensions(&vec![0x11; PACKET_SIZE * 4]), None);
    }
}
