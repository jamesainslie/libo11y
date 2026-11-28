//! A bounded `error.type` for a Rust error type.

use std::borrow::Cow;

/// The `error.type` value semantic conventions reserve for an error whose
/// type is not known or cannot be named usefully.
pub(crate) const ERROR_TYPE_OTHER: &str = "_OTHER";

/// Returns the `error.type` for an error of type `E`: each path in its type
/// name shortened to `<crate>::<Type>`, the Rust analogue of Go's
/// `pkg.Type`, such as `hyper::Error` for `hyper::error::Error`,
/// `tonic::Error` for `tonic::transport::error::Error`, `my_app::ConnError`
/// for `my_app::db::ConnError`, or `a::Wrap<b::Inner>` for
/// `a::x::Wrap<b::y::Inner>`.
///
/// A path in the standard library (`std`, `core`, or `alloc`) keeps its
/// top-level module instead of the crate, so `std::io::Error` (named
/// `std::io::error::Error`) reads `io::Error` and `core::fmt::Error` reads
/// `fmt::Error`. A type with no path, such as `MyError` or `u32`, keeps its
/// bare name. Enclosing functions and closures between the crate and the
/// type are dropped, so the value stays bounded by the types a program
/// defines.
///
/// A trait object or a boxed error, such as
/// `alloc::boxed::Box<dyn core::error::Error + Send + Sync>`, names the
/// wrapper and not the error inside it, so it reads [`ERROR_TYPE_OTHER`], as
/// does a name with nothing usable in it, such as a closure's.
pub(crate) fn short_error_type<E: ?Sized>() -> Cow<'static, str> {
    short_type_name(std::any::type_name::<E>())
}

fn short_type_name(full: &'static str) -> Cow<'static, str> {
    if full.contains("dyn ") {
        return Cow::Borrowed(ERROR_TYPE_OTHER);
    }
    let Some(short) = shorten_paths(full) else {
        return Cow::Borrowed(ERROR_TYPE_OTHER);
    };
    if short.contains('{') || !short.chars().any(char::is_alphanumeric) {
        return Cow::Borrowed(ERROR_TYPE_OTHER);
    }
    short
}

/// Reports whether `c` can be part of a path segment: an identifier or a
/// `{{closure}}`-style marker.
fn is_segment_char(c: char) -> bool {
    c.is_alphanumeric() || matches!(c, '_' | '{' | '}')
}

/// Shortens every path in `full` to `<crate>::<Type>` (see
/// [`short_error_type`]), keeping the punctuation between paths, such as
/// the `<`, `>`, `, ` and `&` of generic arguments and references.
///
/// Returns `None` when any path names `Box`, since a boxed error names the
/// wrapper and not the error inside it.
fn shorten_paths(full: &'static str) -> Option<Cow<'static, str>> {
    if !full.contains("::") {
        return (!is_box_path(full)).then_some(Cow::Borrowed(full));
    }
    let mut out = String::with_capacity(full.len());
    let mut segments: Vec<&str> = Vec::new();
    let mut rest = full;
    loop {
        let end = rest.find(|c| !is_segment_char(c)).unwrap_or(rest.len());
        if end > 0 {
            segments.push(&rest[..end]);
        }
        rest = &rest[end..];
        if let Some(after) = rest.strip_prefix("::") {
            rest = after;
            continue;
        }
        if !push_short_path(&mut out, &segments) {
            return None;
        }
        segments.clear();
        let Some(c) = rest.chars().next() else {
            break;
        };
        out.push(c);
        rest = &rest[c.len_utf8()..];
    }
    Some(Cow::Owned(out))
}

/// Writes the short form of one path to `out`, returning `false` when the
/// path names `Box`.
fn push_short_path(out: &mut String, segments: &[&str]) -> bool {
    let Some(&last) = segments.last() else {
        return true;
    };
    if last == "Box" {
        return false;
    }
    if segments.len() >= 2 && !last.contains('{') {
        let prefix = match segments[0] {
            "std" | "core" | "alloc" if segments.len() >= 3 => segments[1],
            first => first,
        };
        if !prefix.contains('{') {
            out.push_str(prefix);
            out.push_str("::");
        }
    }
    out.push_str(last);
    true
}

/// Reports whether a path with no `::` is a bare `Box<...>`.
fn is_box_path(full: &str) -> bool {
    full == "Box"
        || full.starts_with("Box<")
        || full.contains("<Box<")
        || full.contains(", Box<")
        || full.contains("&Box<")
}

#[cfg(test)]
mod tests {
    use super::*;

    mod nested {
        #[derive(Debug)]
        pub(super) struct DownstreamErr;

        #[derive(Debug)]
        pub(super) struct Wrap<T>(pub(super) T);
    }

    #[test]
    fn keeps_the_crate_and_the_type() {
        assert_eq!(
            short_error_type::<nested::DownstreamErr>(),
            "libo11y_http::DownstreamErr"
        );
        assert_eq!(short_error_type::<std::io::Error>(), "io::Error");
        assert_eq!(short_type_name("std::io::Error"), "io::Error");
        assert_eq!(short_type_name("std::io::error::Error"), "io::Error");
        assert_eq!(short_error_type::<std::fmt::Error>(), "fmt::Error");
        assert_eq!(short_type_name("hyper::error::Error"), "hyper::Error");
        assert_eq!(short_type_name("tonic::transport::Error"), "tonic::Error");
        assert_eq!(
            short_type_name("tonic::transport::error::Error"),
            "tonic::Error"
        );
        assert_eq!(short_type_name("tonic::status::Status"), "tonic::Status");
        assert_eq!(
            short_type_name("my_app::db::ConnError"),
            "my_app::ConnError"
        );
        assert_eq!(
            short_error_type::<nested::Wrap<std::fmt::Error>>(),
            "libo11y_http::Wrap<fmt::Error>"
        );
        assert_eq!(
            short_type_name("a::b::Pair<c::X, d::e::Y>"),
            "a::Pair<c::X, d::Y>"
        );
        assert_eq!(
            short_type_name("mail::MailBox<std::io::Error>"),
            "mail::MailBox<io::Error>"
        );
        assert_eq!(short_type_name("mail::MailBox<E>"), "mail::MailBox<E>");
        assert_eq!(short_type_name("&std::io::error::Error"), "&io::Error");
    }

    #[test]
    fn bare_names_stay_bare() {
        assert_eq!(short_error_type::<u32>(), "u32");
        assert_eq!(short_type_name("MyError"), "MyError");
        assert_eq!(short_type_name("MailBox<E>"), "MailBox<E>");
    }

    #[test]
    fn trait_objects_and_boxes_read_other() {
        assert_eq!(
            short_error_type::<Box<dyn std::error::Error + Send + Sync>>(),
            ERROR_TYPE_OTHER
        );
        assert_eq!(
            short_error_type::<dyn std::error::Error>(),
            ERROR_TYPE_OTHER
        );
        assert_eq!(
            short_error_type::<&dyn std::error::Error>(),
            ERROR_TYPE_OTHER
        );
        assert_eq!(short_error_type::<Box<std::io::Error>>(), ERROR_TYPE_OTHER);
        assert_eq!(
            short_error_type::<nested::Wrap<Box<std::io::Error>>>(),
            ERROR_TYPE_OTHER
        );
        assert_eq!(short_type_name("Box<MyError>"), ERROR_TYPE_OTHER);
        assert_eq!(
            short_type_name("alloc::boxed::Box<dyn core::error::Error + core::marker::Send>"),
            ERROR_TYPE_OTHER
        );
    }

    #[test]
    fn unusable_names_read_other() {
        assert_eq!(short_type_name(""), ERROR_TYPE_OTHER);
        assert_eq!(short_type_name("()"), ERROR_TYPE_OTHER);
        assert_eq!(short_type_name("my::f::{{closure}}"), ERROR_TYPE_OTHER);
        assert_eq!(short_type_name("{{closure}}"), ERROR_TYPE_OTHER);
    }

    #[test]
    fn types_inside_functions_and_closures_keep_their_crate_and_name() {
        // A type defined inside a function keeps the crate, not the function.
        #[derive(Debug)]
        struct LocalErr;

        assert_eq!(short_error_type::<LocalErr>(), "libo11y_http::LocalErr");
        assert_eq!(
            short_type_name("integration::case::{{closure}}::DownstreamErr"),
            "integration::DownstreamErr"
        );
        assert_eq!(
            short_type_name("a::f::{{closure}}::Wrap<b::g::{{closure}}::E>"),
            "a::Wrap<b::E>"
        );
    }
}
