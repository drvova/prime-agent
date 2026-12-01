//! Number literals, read as Steel's lexer reads them (`steel-parser`
//! 0.8.3's `parse_number`): what it takes for a number and what it leaves to
//! be read as a symbol.

use std::fmt::Write;

use super::datum::{Integer, Number, Real};
use super::lexer::LexFailure;

/// A limb of a big integer as it is converted to decimal: nine digits.
const LIMB: u64 = 1_000_000_000;

/// The number `text` spells, `None` when Steel reads it as a symbol; a
/// rational with a zero denominator is refused.
pub(super) fn parse(text: &str) -> Result<Option<Number>, LexFailure> {
    let Some(number) = number(text) else {
        return Ok(None);
    };
    let zero = |real: &Real| {
        matches!(real, Real::Rational(_, Integer::Small(0)))
            || matches!(real, Real::Rational(_, Integer::Big(digits)) if digits == "0")
    };
    let refused = match &number {
        Number::Real(real) => zero(real),
        Number::Rectangular(first, second) | Number::Polar(first, second) => {
            zero(first) || zero(second)
        }
    };
    if refused {
        return Err(LexFailure::ZeroDenominator);
    }
    Ok(Some(number))
}

fn number(text: &str) -> Option<Number> {
    let (text, radix) = match text.get(0..2) {
        Some("#x" | "#X") => (&text[2..], 16),
        Some("#d" | "#D") => (&text[2..], 10),
        Some("#o" | "#O") => (&text[2..], 8),
        Some("#b" | "#B") => (&text[2..], 2),
        _ => (text, 10),
    };
    if let Some((magnitude, angle)) = text.split_once('@') {
        return Some(Number::Polar(real(magnitude, radix)?, real(angle, radix)?));
    }
    // Split at the signs (not one after an exponent's `e`): at most a real
    // part and an imaginary one.
    let mut signs: Vec<usize> = Vec::new();
    let mut letters = text.char_indices();
    while let Some((at, letter)) = letters.next() {
        if letter == '+' || letter == '-' {
            if signs.len() == 2 {
                return None;
            }
            signs.push(at);
        } else if letter == 'e' || letter == 'E' {
            letters.next();
        }
    }
    let unit_or_real = |part: &str| match part {
        "+" => Some(Real::Integer(Integer::Small(1))),
        "-" => Some(Real::Integer(Integer::Small(-1))),
        part => real(part, radix),
    };
    let parts: Vec<&str> = match signs.as_slice() {
        [] | [0] => vec![text],
        [at] | [0, at] => vec![&text[..*at], &text[*at..]],
        _ => return None,
    };
    match parts.as_slice() {
        [only] => match only.strip_suffix('i') {
            None => real(only, radix).map(Number::Real),
            Some(part) => {
                if !part.starts_with(['+', '-']) {
                    return None;
                }
                Some(Number::Rectangular(
                    Real::Integer(Integer::Small(0)),
                    unit_or_real(part)?,
                ))
            }
        },
        [first, second] => match (first.strip_suffix('i'), second.strip_suffix('i')) {
            (None, Some(part)) => Some(Number::Rectangular(
                real(first, radix)?,
                unit_or_real(part)?,
            )),
            (None | Some(_), None) | (Some(_), Some(_)) => None,
        },
        _ => None,
    }
}

fn real(text: &str, radix: u32) -> Option<Real> {
    match text {
        "-inf.0" => return Some(Real::Float(f64::NEG_INFINITY)),
        "+inf.0" => return Some(Real::Float(f64::INFINITY)),
        "+nan.0" | "-nan.0" => return Some(Real::Float(f64::NAN)),
        _ => {}
    }
    let (mut dot, mut exponent, mut slash) = (false, false, None);
    for (at, letter) in text.chars().enumerate() {
        match letter {
            'e' | 'E' if radix < 15 => {
                if exponent {
                    return None;
                }
                exponent = true;
            }
            '/' => {
                if slash.is_some() {
                    return None;
                }
                slash = Some(at);
            }
            '.' => {
                if dot {
                    return None;
                }
                dot = true;
            }
            _ => {}
        }
    }
    if exponent || dot {
        // Steel reads no float in another radix.
        if radix != 10 {
            return None;
        }
        text.parse().ok().map(Real::Float)
    } else if let Some(at) = slash {
        let (numerator, denominator) = text.split_at(at);
        Some(Real::Rational(
            integer(numerator, radix)?,
            integer(&denominator[1..], radix)?,
        ))
    } else {
        integer(text, radix).map(Real::Integer)
    }
}

/// A machine word when the digits fit one, else the digits in decimal, as
/// `isize::from_str_radix` and then `BigInt::from_str_radix` take them: one
/// optional sign, then at least one digit of the radix.
fn integer(text: &str, radix: u32) -> Option<Integer> {
    if let Ok(small) = isize::from_str_radix(text, radix) {
        return Some(Integer::Small(small));
    }
    let (negative, digits) = match text.strip_prefix('-') {
        Some(rest) if !rest.starts_with('+') => (true, rest),
        _ => (false, text),
    };
    let digits = match digits.strip_prefix('+') {
        Some(rest) if !rest.starts_with('+') => rest,
        _ => digits,
    };
    if digits.is_empty() || digits.starts_with('_') {
        return None;
    }
    // Little-endian limbs of nine decimal digits.
    let mut limbs: Vec<u64> = vec![0];
    for letter in digits.chars().filter(|letter| *letter != '_') {
        let digit = u64::from(letter.to_digit(36).filter(|digit| *digit < radix)?);
        let mut carry = digit;
        for limb in &mut limbs {
            let value = *limb * u64::from(radix) + carry;
            *limb = value % LIMB;
            carry = value / LIMB;
        }
        while carry > 0 {
            limbs.push(carry % LIMB);
            carry /= LIMB;
        }
    }
    while limbs.len() > 1 && limbs.last() == Some(&0) {
        limbs.pop();
    }
    let mut decimal = String::new();
    if negative && limbs != [0] {
        decimal.push('-');
    }
    let mut limbs = limbs.iter().rev();
    if let Some(first) = limbs.next() {
        let _ = write!(decimal, "{first}");
    }
    for limb in limbs {
        let _ = write!(decimal, "{limb:09}");
    }
    Some(Integer::Big(decimal))
}
