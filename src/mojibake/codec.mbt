///|
/// Decoders.
///
/// Every decoder is *total*: instead of raising, an undecodable sequence is
/// replaced by U+FFFD and counted in `Decoded::errors`.  That is what makes
/// the detector work — a wrong guess produces a high error count, and a right
/// guess produces zero.

///|
/// windows-1252 differs from ISO-8859-1 only in 0x80..0x9F.  A zero entry is
/// a byte windows-1252 leaves undefined.
let cp1252_high : Array[Int] = [
  0x20AC, 0, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, //
  0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0, 0x017D, 0, //
  0, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, //
  0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0, 0x017E, 0x0178, //
]

///|
/// True when the code page uses a lead byte here.
///
/// EUC-JP's 0x8E and 0x8F prefixes are leads too, but they introduce forms the
/// two-byte table cannot express, so they are handled before this predicate is
/// consulted; what is left for it is the ordinary JIS X 0208 range.
fn is_lead_byte(charset : Charset, byte : Int) -> Bool {
  match charset {
    Charset::Gbk | Charset::Gb18030 | Charset::Big5 =>
      byte >= 0x81 && byte <= 0xFE
    Charset::EucKr | Charset::EucJp => byte >= 0xA1 && byte <= 0xFE
    Charset::ShiftJis =>
      (byte >= 0x81 && byte <= 0x9F) || (byte >= 0xE0 && byte <= 0xEF)
    _ => false
  }
}

///|
/// A second or fourth byte of a GB18030 four-byte sequence is always a digit.
/// That is what makes the two forms distinguishable: the two-byte form never
/// has a trail below 0x40.
fn is_ascii_digit(byte : Int) -> Bool {
  byte >= 0x30 && byte <= 0x39
}

///|
fn replacement_char() -> Char {
  (0xFFFD).unsafe_to_char()
}

///|
/// Decode a two-byte code page.  ASCII passes through, Shift_JIS half-width
/// katakana are computed, everything else goes through the tables.
fn decode_double_byte(bytes : Bytes, charset : Charset) -> Decoded {
  let out = StringBuilder(capacity=bytes.length() + 8)
  let length = bytes.length()
  let mut index = 0
  let mut errors = 0
  let mut chars = 0
  while index < length {
    let byte = bytes[index].to_int()
    if byte < 0x80 {
      out.write_char(byte.unsafe_to_char())
      chars = chars + 1
      index = index + 1
    } else if charset == Charset::ShiftJis && byte >= 0xA1 && byte <= 0xDF {
      out.write_char((0xFF61 + byte - 0xA1).unsafe_to_char())
      chars = chars + 1
      index = index + 1
    } else if charset == Charset::EucJp &&
      byte == 0x8E &&
      index + 1 < length &&
      bytes[index + 1].to_int() >= 0xA1 &&
      bytes[index + 1].to_int() <= 0xDF {
      // EUC-JP spells half-width katakana with an 0x8E prefix; the codepoint
      // arithmetic is the same one Shift_JIS uses without the prefix.
      out.write_char(
        (0xFF61 + bytes[index + 1].to_int() - 0xA1).unsafe_to_char()
      )
      chars = chars + 1
      index = index + 2
    } else if charset == Charset::EucJp && byte == 0x8F && index + 2 < length {
      // JIS X 0212: 0x8F plus two cells.  A miss is reported as an error and
      // advances one byte, so the following bytes still get their own chance.
      let codepoint = jis0212_lookup(
        bytes[index + 1].to_int(),
        bytes[index + 2].to_int(),
      )
      if codepoint != 0 {
        out.write_char(codepoint.unsafe_to_char())
        chars = chars + 1
        index = index + 3
      } else {
        out.write_char(replacement_char())
        chars = chars + 1
        errors = errors + 1
        index = index + 1
      }
    } else if charset == Charset::Gb18030 &&
      is_lead_byte(charset, byte) &&
      index + 3 < length &&
      is_ascii_digit(bytes[index + 1].to_int()) {
      // Four-byte form: lead, digit, lead, digit.  The digit is what tells it
      // apart from the two-byte form, whose trail starts at 0x40.
      let second = bytes[index + 1].to_int()
      let third = bytes[index + 2].to_int()
      let fourth = bytes[index + 3].to_int()
      if third >= 0x81 && third <= 0xFE && is_ascii_digit(fourth) {
        let pointer = (byte - 0x81) * 12600 +
          (second - 0x30) * 1260 +
          (third - 0x81) * 10 +
          (fourth - 0x30)
        let codepoint = gb18030_ptr_codepoint(pointer)
        if codepoint != 0 {
          out.write_char(codepoint.unsafe_to_char())
          chars = chars + 1
          index = index + 4
        } else {
          // The four bytes had the right shape but point at a hole in the
          // standard.  Consume all four and count one error: the shape is
          // unambiguous, so resynchronising one byte at a time would only turn
          // one bad sequence into three.
          out.write_char(replacement_char())
          chars = chars + 1
          errors = errors + 1
          index = index + 4
        }
      } else {
        out.write_char(replacement_char())
        chars = chars + 1
        errors = errors + 1
        index = index + 1
      }
    } else if is_lead_byte(charset, byte) && index + 1 < length {
      let trail = bytes[index + 1].to_int()
      let codepoint = table_lookup(charset, byte, trail)
      if codepoint != 0 {
        out.write_char(codepoint.unsafe_to_char())
        chars = chars + 1
        index = index + 2
      } else {
        out.write_char(replacement_char())
        chars = chars + 1
        errors = errors + 1
        index = index + 1
      }
    } else {
      out.write_char(replacement_char())
      chars = chars + 1
      errors = errors + 1
      index = index + 1
    }
  }
  { text: out.to_string(), errors: errors, chars: chars }
}

///|
/// Count U+FFFD in a lossy decode, plus the total number of characters.
fn count_lossy(text : String) -> (Int, Int) {
  let mut errors = 0
  let mut chars = 0
  for ch in text {
    chars = chars + 1
    if ch == replacement_char() {
      errors = errors + 1
    }
  }
  (errors, chars)
}

///|
/// Whether `byte` is a UTF-8 continuation byte.
fn is_utf8_continuation(byte : Int) -> Bool {
  byte >= 0x80 && byte <= 0xBF
}

///|
/// How many bytes the UTF-8 sequence at `at` occupies, or 0 when the bytes
/// there are not a legal sequence (RFC 3629).
///
/// This looks at the bytes, not at the decoded text.  `decode_lossy` writes a
/// U+FFFD both for a byte it could not read *and* for a U+FFFD that was in the
/// file, so counting the character cannot tell those apart — and a file that
/// legitimately contains the replacement character was being reported as
/// unreadable.  Validating the byte stream separates the two cases: EF BF BD
/// is a well-formed sequence whose character happens to be U+FFFD.
fn utf8_sequence_length(bytes : Bytes, at : Int) -> Int {
  let first = bytes[at].to_int()
  let rest = bytes.length() - at
  if first < 0x80 {
    return 1
  }
  if first < 0xC2 || first > 0xF4 {
    // Continuation bytes with no lead, overlong two-byte forms (C0, C1) and
    // the five- and six-byte forms RFC 3629 retired.
    return 0
  }
  if first <= 0xDF {
    if rest >= 2 && is_utf8_continuation(bytes[at + 1].to_int()) {
      return 2
    }
    return 0
  }
  if first <= 0xEF {
    if rest < 3 || !is_utf8_continuation(bytes[at + 2].to_int()) {
      return 0
    }
    let second = bytes[at + 1].to_int()
    if first == 0xE0 {
      // E0 A0..BF: below A0 the sequence is an overlong form.
      return if second >= 0xA0 && second <= 0xBF { 3 } else { 0 }
    }
    if first == 0xED {
      // ED 80..9F: above 9F are the surrogates, which UTF-8 must not carry.
      return if second >= 0x80 && second <= 0x9F { 3 } else { 0 }
    }
    return if is_utf8_continuation(second) { 3 } else { 0 }
  }
  if rest < 4 || !is_utf8_continuation(bytes[at + 3].to_int()) {
    return 0
  }
  let second = bytes[at + 1].to_int()
  if !is_utf8_continuation(bytes[at + 2].to_int()) {
    return 0
  }
  if first == 0xF0 {
    // F0 90..BF: below 90 is an overlong form.
    return if second >= 0x90 && second <= 0xBF { 4 } else { 0 }
  }
  if first == 0xF4 {
    // F4 80..8F: above 8F is past U+10FFFF.
    return if second >= 0x80 && second <= 0x8F { 4 } else { 0 }
  }
  return if is_utf8_continuation(second) { 4 } else { 0 }
}

///|
/// Count the byte sequences UTF-8 cannot read.
fn utf8_error_count(bytes : Bytes) -> Int {
  let mut errors = 0
  let mut at = 0
  while at < bytes.length() {
    let width = utf8_sequence_length(bytes, at)
    if width == 0 {
      errors = errors + 1
      at = at + 1
    } else {
      at = at + width
    }
  }
  errors
}

///|
fn decode_utf8(bytes : Bytes) -> Decoded {
  // `ignore_bom` keeps a leading EF BB BF out of the text; it is a signature,
  // not content, and every other instance of EF BB BF is still U+FFFD.
  let text = @utf8.decode_lossy(bytes, ignore_bom=true)
  let errors = utf8_error_count(bytes)
  let (_, chars) = count_lossy(text)
  { text: text, errors: errors, chars: chars }
}

///|
fn decode_utf16(bytes : Bytes, little_endian : Bool) -> Decoded {
  let endianness = if little_endian {
    @utf16.Endian::Little
  } else {
    @utf16.Endian::Big
  }
  let text = @utf16.decode_lossy(bytes, ignore_bom=true, endianness=endianness)
  let (errors, chars) = count_lossy(text)
  { text: text, errors: errors, chars: chars }
}

///|
/// Decode UTF-32.  Each code unit is a full code point, so the only thing a
/// strict decoder has to reject is a value outside Unicode: above U+10FFFF,
/// or inside the surrogate range (which UTF-32 must never carry).
///
/// The length check matters more than it looks.  UTF-32 is fixed-width, so a
/// stream whose length is not a multiple of four is not UTF-32 at all, yet a
/// lossy decoder would happily produce text from the prefix.  Counting the
/// leftover bytes as errors keeps such a stream from winning detection.
fn decode_utf32(bytes : Bytes, little_endian : Bool) -> Decoded {
  let out = StringBuilder(capacity=bytes.length() / 2 + 8)
  let length = bytes.length()
  let mut index = 0
  let mut errors = 0
  let mut chars = 0
  let mut first = true
  while index + 3 < length {
    let b0 = bytes[index].to_int()
    let b1 = bytes[index + 1].to_int()
    let b2 = bytes[index + 2].to_int()
    let b3 = bytes[index + 3].to_int()
    // The high byte decides whether the value can be in range at all; check it
    // before shifting so the arithmetic never has to rely on wrapping.
    let mut codepoint = -1
    if little_endian {
      if b3 <= 0x10 {
        codepoint = b0 + (b1 << 8) + (b2 << 16) + (b3 << 24)
      }
    } else if b0 <= 0x10 {
      codepoint = b3 + (b2 << 8) + (b1 << 16) + (b0 << 24)
    }
    let valid = codepoint >= 0 &&
      codepoint <= 0x10FFFF &&
      !(codepoint >= 0xD800 && codepoint <= 0xDFFF)
    if valid {
      // Drop a leading byte-order mark, matching what the UTF-8 and UTF-16
      // decoders do with `ignore_bom`.
      if !(first && codepoint == 0xFEFF) {
        out.write_char(codepoint.unsafe_to_char())
        chars = chars + 1
      }
    } else {
      out.write_char(replacement_char())
      chars = chars + 1
      errors = errors + 1
    }
    first = false
    index = index + 4
  }
  // A trailing partial unit can never be valid UTF-32.
  while index < length {
    out.write_char(replacement_char())
    chars = chars + 1
    errors = errors + 1
    index = index + 1
  }
  { text: out.to_string(), errors: errors, chars: chars }
}

///|
fn decode_latin1(bytes : Bytes) -> Decoded {
  let out = StringBuilder(capacity=bytes.length() + 8)
  let length = bytes.length()
  let mut index = 0
  while index < length {
    out.write_char(bytes[index].to_int().unsafe_to_char())
    index = index + 1
  }
  { text: out.to_string(), errors: 0, chars: length }
}

///|
fn decode_cp1252(bytes : Bytes) -> Decoded {
  let out = StringBuilder(capacity=bytes.length() + 8)
  let length = bytes.length()
  let mut index = 0
  let mut errors = 0
  while index < length {
    let byte = bytes[index].to_int()
    if byte >= 0x80 && byte <= 0x9F {
      let codepoint = cp1252_high[byte - 0x80]
      if codepoint == 0 {
        out.write_char(replacement_char())
        errors = errors + 1
      } else {
        out.write_char(codepoint.unsafe_to_char())
      }
    } else {
      out.write_char(byte.unsafe_to_char())
    }
    index = index + 1
  }
  { text: out.to_string(), errors: errors, chars: length }
}

///|
/// Decode `bytes` under `charset`, replacing and counting malformed input.
pub fn decode(bytes : Bytes, charset : Charset) -> Decoded {
  match charset {
    Charset::Utf8 => decode_utf8(bytes)
    Charset::Utf16Le => decode_utf16(bytes, true)
    Charset::Utf16Be => decode_utf16(bytes, false)
    Charset::Utf32Le => decode_utf32(bytes, true)
    Charset::Utf32Be => decode_utf32(bytes, false)
    Charset::Latin1 => decode_latin1(bytes)
    Charset::Cp1252 => decode_cp1252(bytes)
    Charset::Gbk
    | Charset::Gb18030
    | Charset::Big5
    | Charset::ShiftJis
    | Charset::EucJp
    | Charset::EucKr => decode_double_byte(bytes, charset)
  }
}

///|
/// Convenience wrapper that only returns the text.
pub fn decode_text(bytes : Bytes, charset : Charset) -> String {
  decode(bytes, charset).text
}
