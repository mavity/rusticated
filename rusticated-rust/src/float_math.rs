//! Standard `f32` and `f64` mathematical methods backed by pure-Rust `libm`.
//!
//! In standard Rust, these inherent methods live in `std` rather than `core`.
//! Because `rusticated-rust` replaces `std`, we provide them here using
//! `#[rustc_allow_incoherent_impl]` and `libm` with zero C dependencies.

#[allow(missing_docs, clippy::all, clippy::pedantic, clippy::nursery)]
impl f32 {
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn floor(self) -> f32 { libm::floorf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn ceil(self) -> f32 { libm::ceilf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn round(self) -> f32 { libm::roundf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn round_ties_even(self) -> f32 { libm::rintf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn trunc(self) -> f32 { libm::truncf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn fract(self) -> f32 { self - self.trunc() }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn mul_add(self, a: f32, b: f32) -> f32 { libm::fmaf(self, a, b) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn div_euclid(self, rhs: f32) -> f32 {
        let q = (self / rhs).trunc();
        if self % rhs < 0.0 {
            return if rhs > 0.0 { q - 1.0 } else { q + 1.0 };
        }
        q
    }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn rem_euclid(self, rhs: f32) -> f32 {
        let r = self % rhs;
        if r < 0.0 { r + rhs.abs() } else { r }
    }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn powi(self, n: i32) -> f32 { libm::powf(self, n as f32) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn powf(self, n: f32) -> f32 { libm::powf(self, n) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn sqrt(self) -> f32 { libm::sqrtf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn exp(self) -> f32 { libm::expf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn exp2(self) -> f32 { libm::exp2f(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn ln(self) -> f32 { libm::logf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn log(self, base: f32) -> f32 { self.ln() / base.ln() }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn log2(self) -> f32 { libm::log2f(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn log10(self) -> f32 { libm::log10f(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn cbrt(self) -> f32 { libm::cbrtf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn hypot(self, other: f32) -> f32 { libm::hypotf(self, other) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn sin(self) -> f32 { libm::sinf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn cos(self) -> f32 { libm::cosf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn tan(self) -> f32 { libm::tanf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn asin(self) -> f32 { libm::asinf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn acos(self) -> f32 { libm::acosf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn atan(self) -> f32 { libm::atanf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn atan2(self, other: f32) -> f32 { libm::atan2f(self, other) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn sin_cos(self) -> (f32, f32) { libm::sincosf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn exp_m1(self) -> f32 { libm::expm1f(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn ln_1p(self) -> f32 { libm::log1pf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn sinh(self) -> f32 { libm::sinhf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn cosh(self) -> f32 { libm::coshf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn tanh(self) -> f32 { libm::tanhf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn asinh(self) -> f32 { libm::asinhf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn acosh(self) -> f32 { libm::acoshf(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn atanh(self) -> f32 { libm::atanhf(self) }
}

#[allow(missing_docs, clippy::all, clippy::pedantic, clippy::nursery)]
impl f64 {
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn floor(self) -> f64 { libm::floor(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn ceil(self) -> f64 { libm::ceil(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn round(self) -> f64 { libm::round(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn round_ties_even(self) -> f64 { libm::rint(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn trunc(self) -> f64 { libm::trunc(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn fract(self) -> f64 { self - self.trunc() }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn mul_add(self, a: f64, b: f64) -> f64 { libm::fma(self, a, b) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn div_euclid(self, rhs: f64) -> f64 {
        let q = (self / rhs).trunc();
        if self % rhs < 0.0 {
            return if rhs > 0.0 { q - 1.0 } else { q + 1.0 };
        }
        q
    }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn rem_euclid(self, rhs: f64) -> f64 {
        let r = self % rhs;
        if r < 0.0 { r + rhs.abs() } else { r }
    }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn powi(self, n: i32) -> f64 { libm::pow(self, f64::from(n)) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn powf(self, n: f64) -> f64 { libm::pow(self, n) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn sqrt(self) -> f64 { libm::sqrt(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn exp(self) -> f64 { libm::exp(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn exp2(self) -> f64 { libm::exp2(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn ln(self) -> f64 { libm::log(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn log(self, base: f64) -> f64 { self.ln() / base.ln() }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn log2(self) -> f64 { libm::log2(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn log10(self) -> f64 { libm::log10(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn cbrt(self) -> f64 { libm::cbrt(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn hypot(self, other: f64) -> f64 { libm::hypot(self, other) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn sin(self) -> f64 { libm::sin(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn cos(self) -> f64 { libm::cos(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn tan(self) -> f64 { libm::tan(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn asin(self) -> f64 { libm::asin(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn acos(self) -> f64 { libm::acos(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn atan(self) -> f64 { libm::atan(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn atan2(self, other: f64) -> f64 { libm::atan2(self, other) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn sin_cos(self) -> (f64, f64) { libm::sincos(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn exp_m1(self) -> f64 { libm::expm1(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn ln_1p(self) -> f64 { libm::log1p(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn sinh(self) -> f64 { libm::sinh(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn cosh(self) -> f64 { libm::cosh(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn tanh(self) -> f64 { libm::tanh(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn asinh(self) -> f64 { libm::asinh(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn acosh(self) -> f64 { libm::acosh(self) }
    #[rustc_allow_incoherent_impl]
    #[inline]
    pub fn atanh(self) -> f64 { libm::atanh(self) }
}
