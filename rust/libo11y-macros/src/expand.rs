//! The code `#[derive(Redact)]` generates.

use proc_macro2::{Spacing, Span, TokenStream, TokenTree};
use quote::{ToTokens, format_ident, quote, quote_spanned};
use syn::ext::IdentExt;
use syn::spanned::Spanned;
use syn::{Data, DataEnum, DeriveInput, Field, Fields, Ident, Index, Path, Type, parse_quote};

use crate::attr::{self, Declared, Level, Site};

/// Expands the derive for `input`, naming the runtime crate `default_krate`
/// unless the container overrides it with `#[o11y(crate = "...")]`.
pub(crate) fn derive(input: &DeriveInput, default_krate: &Path) -> syn::Result<TokenStream> {
    let container = attr::parse(&input.attrs, Site::Container)?;
    let const_params: Vec<String> = input
        .generics
        .const_params()
        .map(|p| p.ident.unraw().to_string())
        .collect();
    let mut cx = Context {
        krate: container
            .krate
            .clone()
            .unwrap_or_else(|| default_krate.clone()),
        type_name: input.ident.unraw().to_string(),
        params: input
            .generics
            .params
            .iter()
            .filter_map(|p| match p {
                syn::GenericParam::Type(tp) => Some(tp.ident.unraw().to_string()),
                syn::GenericParam::Const(cp) => Some(cp.ident.unraw().to_string()),
                syn::GenericParam::Lifetime(_) => None,
            })
            .collect(),
        const_params,
        floor: container.level,
        warnings: Vec::new(),
        rendered_types: Vec::new(),
    };
    let type_name = cx.type_name.clone();
    warn_unknown(&mut cx.warnings, &container, &type_name);
    let body = match &input.data {
        Data::Struct(data) => cx.struct_body(&data.fields)?,
        Data::Enum(data) => cx.enum_body(data)?,
        Data::Union(data) => {
            return Err(syn::Error::new(
                data.union_token.span,
                "Redact cannot be derived for a union: which field is live is unknown, so \
                 nothing could render safely. Wrap the value in libo11y_redact::Secret instead",
            ));
        }
    };
    Ok(cx.impls(input, &body))
}

/// What one expansion accumulates while it walks the input.
struct Context {
    krate: Path,
    type_name: String,
    /// The container's type and const generic parameter names, normalized
    /// without any `r#` raw-identifier prefix.
    params: Vec<String>,
    /// The container's const generic parameter names (normalized without `r#`),
    /// which `syn` parses as bare `Type::Path` arguments inside angle brackets
    /// and must never receive a `N: Redact` bound.
    const_params: Vec<String>,
    /// The container's own level, a floor over every field.
    floor: Level,
    warnings: Vec<TokenStream>,
    /// The types of every rendered field, which decide the bounds.
    rendered_types: Vec<RenderedType>,
}

/// The type of a rendered field, and whether the field declares
/// `#[o11y(recursive)]`.
struct RenderedType {
    ty: Type,
    recursive: bool,
}

impl Context {
    fn struct_body(&mut self, fields: &Fields) -> syn::Result<TokenStream> {
        let shape = Shape::new(
            fields,
            self.floor,
            &self.type_name,
            &self.params,
            &mut self.warnings,
        )?;
        shape.collect_rendered_types(&mut self.rendered_types);
        let record = shape.record(&self.krate, &self.type_name, None);
        let pattern = shape.pattern(&quote!(Self));
        Ok(quote! {
            match self {
                #pattern => #record,
            }
        })
    }

    fn enum_body(&mut self, data: &DataEnum) -> syn::Result<TokenStream> {
        if data.variants.is_empty() {
            return Ok(quote!(match *self {}));
        }
        let krate = self.krate.clone();
        let mut arms = Vec::with_capacity(data.variants.len());
        for (index, variant) in data.variants.iter().enumerate() {
            let declared = attr::parse(&variant.attrs, Site::Variant)?;
            let variant_name = variant.ident.unraw().to_string();
            let path = format!("{}::{variant_name}", self.type_name);
            warn_unknown(&mut self.warnings, &declared, &path);
            let floor = self.floor.max(declared.level);
            let ident = &variant.ident;
            if floor.hides_value() {
                arms.push(quote!(Self::#ident { .. } => #krate::Protected::Redacted,));
                continue;
            }
            let shape = Shape::new(
                &variant.fields,
                floor,
                &path,
                &self.params,
                &mut self.warnings,
            )?;
            shape.collect_rendered_types(&mut self.rendered_types);
            let index = u32::try_from(index).map_err(|_| {
                syn::Error::new(variant.span(), "Redact supports at most u32::MAX variants")
            })?;
            let record = shape.record(&krate, &self.type_name, Some((index, &variant_name)));
            let floor = level_tokens(&krate, declared.level);
            let pattern = shape.pattern(&quote!(Self::#ident));
            // The record goes through the floor as a whole, not only its
            // fields: under a mask floor the variant name is data too.
            arms.push(quote! {
                #pattern => {
                    let __o11y_floor = ::core::cmp::max(__o11y_floor, #floor);
                    #krate::Protected::at_floor(#record, __o11y_floor)
                }
            });
        }
        Ok(quote! {
            match self {
                #(#arms)*
            }
        })
    }

    /// The four implementations, every surface rendering through
    /// `Redact::redact`, and the warnings.
    fn impls(&self, input: &DeriveInput, body: &TokenStream) -> TokenStream {
        let krate = &self.krate;
        let generics = bounded_generics(
            input,
            &self.type_name,
            krate,
            &self.params,
            &self.const_params,
            &self.rendered_types,
        );
        let (impl_generics, ty_generics, where_clause) = generics.split_for_impl();
        let ident = &input.ident;
        let container_floor = level_tokens(krate, self.floor);
        let warnings = &self.warnings;
        quote! {
            #(#warnings)*

            #[automatically_derived]
            impl #impl_generics #krate::Redact for #ident #ty_generics #where_clause {
                fn redact(&self, __o11y_floor: #krate::Protection) -> #krate::Protected {
                    #[allow(unused_imports)]
                    use #krate::__private::{
                        RenderDebug as _, RenderDisplay as _, RenderOptionDebug as _,
                        RenderOptionDisplay as _, RenderRedact as _,
                    };
                    let __o11y_floor = ::core::cmp::max(__o11y_floor, #container_floor);
                    if #krate::Protection::hides_value(__o11y_floor) {
                        return #krate::Protected::Redacted;
                    }
                    let ::core::option::Option::Some(_o11y_depth) = #krate::__private::enter()
                    else {
                        return #krate::Protected::Redacted;
                    };
                    #body
                }
            }

            #[automatically_derived]
            impl #impl_generics ::core::fmt::Debug for #ident #ty_generics #where_clause {
                fn fmt(&self, f: &mut ::core::fmt::Formatter<'_>) -> ::core::fmt::Result {
                    ::core::fmt::Debug::fmt(
                        &#krate::Redact::redact(self, #krate::Protection::Passthrough),
                        f,
                    )
                }
            }

            #[automatically_derived]
            impl #impl_generics ::core::fmt::Display for #ident #ty_generics #where_clause {
                fn fmt(&self, f: &mut ::core::fmt::Formatter<'_>) -> ::core::fmt::Result {
                    ::core::fmt::Display::fmt(
                        &#krate::Redact::redact(self, #krate::Protection::Passthrough),
                        f,
                    )
                }
            }

            #[automatically_derived]
            impl #impl_generics #krate::__private::serde::Serialize
                for #ident #ty_generics #where_clause
            {
                fn serialize<__O11yS>(
                    &self,
                    serializer: __O11yS,
                ) -> ::core::result::Result<__O11yS::Ok, __O11yS::Error>
                where
                    __O11yS: #krate::__private::serde::Serializer,
                {
                    #krate::__private::serde::Serialize::serialize(
                        &#krate::Redact::redact(self, #krate::Protection::Passthrough),
                        serializer,
                    )
                }
            }
        }
    }
}

/// The fields of a struct or variant, each with its declared level.
struct Shape<'a> {
    kind: ShapeKind,
    members: Vec<Member<'a>>,
}

#[derive(Clone, Copy)]
enum ShapeKind {
    Named,
    Unnamed,
    Unit,
}

struct Member<'a> {
    field: &'a Field,
    /// The field's name in the rendering, or its position.
    name: String,
    /// How the field is reached in a pattern: its name or its index.
    access: TokenStream,
    /// The local the pattern binds the field to.
    binding: Ident,
    /// The field's own level combined with every floor known at compile
    /// time around it.
    level: Level,
    /// Whether the field's type mentions a type or const parameter of the
    /// container, so it renders through `Redact` alone.
    generic: bool,
    /// Whether the field declares `#[o11y(recursive)]`.
    recursive: bool,
}

impl<'a> Shape<'a> {
    fn new(
        fields: &'a Fields,
        floor: Level,
        owner: &str,
        params: &[String],
        warnings: &mut Vec<TokenStream>,
    ) -> syn::Result<Self> {
        let kind = match fields {
            Fields::Named(_) => ShapeKind::Named,
            Fields::Unnamed(_) => ShapeKind::Unnamed,
            Fields::Unit => ShapeKind::Unit,
        };
        let mut members = Vec::with_capacity(fields.len());
        for (index, field) in fields.iter().enumerate() {
            let declared = attr::parse(&field.attrs, Site::Member)?;
            let (name, access) = match &field.ident {
                Some(ident) => (ident.unraw().to_string(), ident.to_token_stream()),
                None => (index.to_string(), Index::from(index).to_token_stream()),
            };
            warn_unknown(warnings, &declared, &format!("{owner}.{name}"));
            members.push(Member {
                field,
                name,
                access,
                binding: format_ident!("__o11y_f{index}"),
                level: floor.max(declared.level),
                generic: mentions_generic(&field.ty, params),
                recursive: declared.recursive,
            });
        }
        Ok(Self { kind, members })
    }

    /// The members whose value renders, so their types need a bound.
    fn rendered(&self) -> impl Iterator<Item = &Member<'a>> {
        self.members.iter().filter(|m| !m.level.hides_value())
    }

    fn collect_rendered_types(&self, types: &mut Vec<RenderedType>) {
        types.extend(self.rendered().map(|m| RenderedType {
            ty: m.field.ty.clone(),
            recursive: m.recursive,
        }));
    }

    /// A braced pattern binding every rendered field, which works for
    /// named, tuple and unit shapes alike: `Self { card: __o11y_f0, .. }`.
    fn pattern(&self, path: &TokenStream) -> TokenStream {
        let bindings = self.rendered().map(|m| {
            let access = &m.access;
            let binding = &m.binding;
            quote!(#access: #binding)
        });
        quote!(#path { #(#bindings,)* .. })
    }

    /// The expression building this shape's `Protected::Record`.
    fn record(&self, krate: &Path, type_name: &str, variant: Option<(u32, &str)>) -> TokenStream {
        let variant = variant.map_or_else(
            || quote!(::core::option::Option::None),
            |(index, name)| quote!(::core::option::Option::Some(#krate::Variant::new(#index, #name))),
        );
        let values = self
            .members
            .iter()
            .filter(|m| m.level != Level::Omit)
            .map(|m| (m, m.value(krate)));
        let fields = match self.kind {
            ShapeKind::Named => {
                let entries = values.map(|(m, value)| {
                    let name = &m.name;
                    quote!((#name, #value))
                });
                quote!(#krate::Fields::Named(#krate::__private::vec![#(#entries),*]))
            }
            // A newtype is decided by the declared fields, so omitting one of
            // two fields keeps a tuple a tuple.
            ShapeKind::Unnamed
                if self.members.len() == 1 && self.members[0].level != Level::Omit =>
            {
                let value = values.map(|(_, value)| value);
                quote!(#krate::Fields::Newtype(#krate::__private::Box::new(#(#value)*)))
            }
            ShapeKind::Unnamed => {
                let entries = values.map(|(_, value)| value);
                quote!(#krate::Fields::Unnamed(#krate::__private::vec![#(#entries),*]))
            }
            ShapeKind::Unit => quote!(#krate::Fields::Unit),
        };
        quote! {
            #krate::Protected::Record(#krate::Record::new(#type_name, #variant, #fields))
        }
    }
}

impl Member<'_> {
    /// The expression rendering this member under the floor in scope.
    ///
    /// A field whose type mentions a type or const parameter calls its
    /// `Redact` directly, so a generic field without one is a compile error
    /// rather than a silent fallback to its text. Any other field goes
    /// through the probe, which picks the most capable rendering the field's
    /// type allows, by autoref specialization: its own `Redact`, then for an
    /// `Option` its inner `Display`, then `Display`, then for an `Option`
    /// its inner `Debug`, then `Debug`. A type with none of them is a
    /// compile error unless the field is redacted or omitted. The floor is
    /// enforced on the result whatever the rendering returned.
    fn value(&self, krate: &Path) -> TokenStream {
        if self.level.hides_value() {
            return quote!(#krate::Protected::Redacted);
        }
        let binding = &self.binding;
        let floor = match self.level {
            Level::Passthrough => quote!(__o11y_floor),
            level => {
                let level = level_tokens(krate, level);
                quote!(::core::cmp::max(__o11y_floor, #level))
            }
        };
        // Errors point at the field's type, while names resolve at the call
        // site like the rest of the expansion: a type written inside a
        // `macro_rules!` body must not hide the locals from the probe.
        let span = Span::call_site().located_at(self.field.ty.span());
        let render = if self.generic {
            quote_spanned! {span=>
                #krate::Redact::redact(#binding, __o11y_field_floor)
            }
        } else {
            quote_spanned! {span=>
                (&&&&&#krate::__private::Probe(#binding)).__o11y_render(__o11y_field_floor)
            }
        };
        quote! {{
            let __o11y_field_floor = #floor;
            #krate::Protected::at_floor(#render, __o11y_field_floor)
        }}
    }
}

fn level_tokens(krate: &Path, level: Level) -> TokenStream {
    match level {
        Level::Passthrough => quote!(#krate::Protection::Passthrough),
        Level::Mask => quote!(#krate::Protection::Mask),
        Level::Redact => quote!(#krate::Protection::Redact),
        Level::Omit => quote!(#krate::Protection::Omit),
    }
}

/// Adds `FieldType: Redact` for every rendered field whose type mentions a
/// type or const parameter. Such a field calls its `Redact` directly, so the
/// where clause must prove it: a type such as `Wrap<T>` or `Payload<N>` with
/// a hand-written `Redact` renders through it, and a generic field type
/// without one is a compile error rather than a fallback to its `Display`.
/// Bounding the whole field type, rather than `T` as serde does, also covers
/// associated types (`T::Output`) and lets `Secret<T>` or `PhantomData<T>`
/// hold any `T`. Fields that are redacted or omitted are never rendered and
/// add no bound.
///
/// A field type that names the deriving type itself, such as
/// `Option<Box<Node<T>>>` or `Vec<Self>`, cannot be bounded directly because
/// proving it would recurse into the impl being declared (E0275). Instead,
/// non-self sub-types alongside the recursion (such as `K` in
/// `BTreeMap<K, Trie<K, V>>` or `T` in `Option<(T, Box<List<T>>)>`) still get
/// bounded, while the self-reference itself is skipped. The derive finds the
/// self-reference on its own only where no other type can hide behind the
/// name (see [`is_self_type_path`]). A `#[o11y(recursive)]` field also
/// skips a path to the deriving type's name through `crate::` or `super::`,
/// and bounds the parts of any other generic path rather than the path, so
/// a type alias that hides the recursion is not bounded whole either.
fn bounded_generics(
    input: &DeriveInput,
    own_name: &str,
    krate: &Path,
    params: &[String],
    const_params: &[String],
    rendered: &[RenderedType],
) -> syn::Generics {
    let mut generics = input.generics.clone();
    let mut seen: Vec<String> = Vec::new();
    for field in rendered {
        let mut collector = BoundCollector {
            own: Own {
                name: own_name,
                recursive: field.recursive,
            },
            params,
            const_params,
            krate,
            seen: &mut seen,
            generics: &mut generics,
        };
        collector.visit(&field.ty);
    }
    generics
}

/// The deriving type's unraw name, and whether the field being bounded
/// declares `#[o11y(recursive)]`.
#[derive(Clone, Copy)]
struct Own<'a> {
    name: &'a str,
    recursive: bool,
}

impl Own<'_> {
    /// Reports whether `tp` names the deriving type: unambiguously, or for
    /// a recursive field through any path ending in its name.
    fn is_named_by(self, tp: &syn::TypePath) -> bool {
        is_self_type_path(tp, self.name)
            || (self.recursive
                && tp.qself.is_none()
                && tp
                    .path
                    .segments
                    .last()
                    .is_some_and(|seg| seg.ident.unraw() == self.name))
    }

    /// Reports whether `ty` is walked into rather than bounded whole.
    fn descends_into(self, ty: &Type) -> bool {
        if !self.recursive {
            return contains_self_type(ty, self.name);
        }
        match ty {
            Type::Path(tp) => {
                self.is_named_by(tp)
                    || tp.qself.as_ref().is_some_and(|q| self.descends_into(&q.ty))
                    || tp.path.segments.iter().any(|seg| match &seg.arguments {
                        syn::PathArguments::AngleBracketed(args) => args.args.iter().any(|arg| {
                            matches!(
                                arg,
                                syn::GenericArgument::Type(_)
                                    | syn::GenericArgument::AssocType(_)
                                    | syn::GenericArgument::Const(_)
                            )
                        }),
                        _ => false,
                    })
            }
            Type::Tuple(_)
            | Type::Array(_)
            | Type::Slice(_)
            | Type::Reference(_)
            | Type::Paren(_)
            | Type::Group(_) => true,
            _ => false,
        }
    }
}

fn is_const_param_type(ty: &Type, const_params: &[String]) -> bool {
    let Type::Path(tp) = ty else {
        return false;
    };
    tp.qself.is_none()
        && tp.path.leading_colon.is_none()
        && tp.path.segments.len() == 1
        && tp.path.segments[0].arguments.is_empty()
        && const_params
            .iter()
            .any(|p| tp.path.segments[0].ident.unraw() == p)
}

struct BoundCollector<'a> {
    own: Own<'a>,
    params: &'a [String],
    const_params: &'a [String],
    krate: &'a Path,
    seen: &'a mut Vec<String>,
    generics: &'a mut syn::Generics,
}

impl BoundCollector<'_> {
    fn visit(&mut self, ty: &Type) {
        if !mentions_params(ty, self.params) || is_const_param_type(ty, self.const_params) {
            return;
        }
        if !self.own.descends_into(ty) {
            // syn compares types only with its extra-traits feature, so the
            // tokens deduplicate the bounds.
            let text = ty.to_token_stream().to_string();
            if !self.seen.contains(&text) {
                self.seen.push(text);
                let krate = self.krate;
                self.generics
                    .make_where_clause()
                    .predicates
                    .push(parse_quote!(#ty: #krate::Redact));
            }
            return;
        }
        match ty {
            Type::Path(tp) => {
                if self.own.is_named_by(tp) {
                    return;
                }
                if let Some(qself) = &tp.qself {
                    self.visit(&qself.ty);
                }
                for seg in &tp.path.segments {
                    if let syn::PathArguments::AngleBracketed(args) = &seg.arguments {
                        for arg in &args.args {
                            if let syn::GenericArgument::Type(inner) = arg {
                                self.visit(inner);
                            } else if let syn::GenericArgument::AssocType(assoc) = arg {
                                self.visit(&assoc.ty);
                            }
                        }
                    }
                }
            }
            Type::Tuple(tuple) => {
                for elem in &tuple.elems {
                    self.visit(elem);
                }
            }
            Type::Array(array) => self.visit(&array.elem),
            Type::Slice(slice) => self.visit(&slice.elem),
            Type::Reference(reference) => self.visit(&reference.elem),
            Type::Paren(paren) => self.visit(&paren.elem),
            Type::Group(group) => self.visit(&group.elem),
            _ => {}
        }
    }
}

/// Reports whether `tp` names the deriving type `own` unambiguously: `Self`,
/// the bare name, or `self::` and the name. Rust's namespaces let none of
/// these name another type in the module that defines `own`. A `crate::` or
/// `super::` path may name a different type of the same name, so it counts
/// only on a `#[o11y(recursive)]` field (see [`Own::is_named_by`]). Should a
/// path counted here name another type after all, as `self::Node` does
/// for a `Node` declared inside a function body, the field still renders
/// only through that type's `Redact` or fails to compile, and never falls
/// back to its `Display`.
fn is_self_type_path(tp: &syn::TypePath, own: &str) -> bool {
    if tp.qself.is_some() || tp.path.leading_colon.is_some() {
        return false;
    }
    let segs = &tp.path.segments;
    match segs.len() {
        1 => segs[0].ident == "Self" || segs[0].ident.unraw() == own,
        2 => {
            segs[0].ident == "self" && segs[0].arguments.is_empty() && segs[1].ident.unraw() == own
        }
        _ => false,
    }
}

fn contains_self_type(ty: &Type, own: &str) -> bool {
    match ty {
        Type::Path(tp) => {
            if is_self_type_path(tp, own) {
                return true;
            }
            if tp
                .qself
                .as_ref()
                .is_some_and(|q| contains_self_type(&q.ty, own))
            {
                return true;
            }
            tp.path.segments.iter().any(|seg| match &seg.arguments {
                syn::PathArguments::AngleBracketed(args) => args.args.iter().any(|arg| match arg {
                    syn::GenericArgument::Type(inner) => contains_self_type(inner, own),
                    syn::GenericArgument::AssocType(assoc) => contains_self_type(&assoc.ty, own),
                    _ => false,
                }),
                _ => false,
            })
        }
        Type::Tuple(tuple) => tuple.elems.iter().any(|e| contains_self_type(e, own)),
        Type::Array(array) => contains_self_type(&array.elem, own),
        Type::Slice(slice) => contains_self_type(&slice.elem, own),
        Type::Reference(reference) => contains_self_type(&reference.elem, own),
        Type::Paren(paren) => contains_self_type(&paren.elem, own),
        Type::Group(group) => contains_self_type(&group.elem, own),
        _ => false,
    }
}

/// Reports whether `ty` references any of `params` (type or const parameters
/// of the container) without falsely matching qualified path segments such as
/// `wire::N` or `wire::T`.
fn mentions_params(ty: &Type, params: &[String]) -> bool {
    !params.is_empty() && type_mentions_param(ty, params, false)
}

/// Reports whether `ty` depends on the container's generic type or const
/// parameters, including via `Self` when the container is generic.
fn mentions_generic(ty: &Type, params: &[String]) -> bool {
    !params.is_empty() && type_mentions_param(ty, params, true)
}

fn is_param_ident(ident: &Ident, params: &[String], include_self: bool) -> bool {
    (include_self && ident == "Self") || {
        let unraw = ident.unraw();
        params.iter().any(|p| unraw == p)
    }
}

fn path_mentions_param(
    qself: Option<&syn::QSelf>,
    path: &Path,
    params: &[String],
    include_self: bool,
) -> bool {
    if qself.is_some_and(|q| type_mentions_param(&q.ty, params, include_self)) {
        return true;
    }
    if qself.is_none()
        && path.leading_colon.is_none()
        && path
            .segments
            .first()
            .is_some_and(|seg| is_param_ident(&seg.ident, params, include_self))
    {
        return true;
    }
    path.segments
        .iter()
        .any(|seg| path_args_mention_param(&seg.arguments, params, include_self))
}

fn angle_bracketed_mentions_param(
    args: &syn::AngleBracketedGenericArguments,
    params: &[String],
    include_self: bool,
) -> bool {
    args.args.iter().any(|arg| match arg {
        syn::GenericArgument::Type(inner) => type_mentions_param(inner, params, include_self),
        syn::GenericArgument::AssocType(assoc) => {
            assoc
                .generics
                .as_ref()
                .is_some_and(|g| angle_bracketed_mentions_param(g, params, include_self))
                || type_mentions_param(&assoc.ty, params, include_self)
        }
        syn::GenericArgument::Const(expr) => expr_mentions_param(expr, params, include_self),
        syn::GenericArgument::AssocConst(ac) => {
            ac.generics
                .as_ref()
                .is_some_and(|g| angle_bracketed_mentions_param(g, params, include_self))
                || expr_mentions_param(&ac.value, params, include_self)
        }
        syn::GenericArgument::Constraint(c) => {
            c.generics
                .as_ref()
                .is_some_and(|g| angle_bracketed_mentions_param(g, params, include_self))
                || bounds_mention_param(&c.bounds, params, include_self)
        }
        _ => false,
    })
}

fn path_args_mention_param(
    args: &syn::PathArguments,
    params: &[String],
    include_self: bool,
) -> bool {
    match args {
        syn::PathArguments::None => false,
        syn::PathArguments::AngleBracketed(args) => {
            angle_bracketed_mentions_param(args, params, include_self)
        }
        syn::PathArguments::Parenthesized(args) => {
            args.inputs
                .iter()
                .any(|arg| type_mentions_param(&arg.ty, params, include_self))
                || return_type_mentions_param(&args.output, params, include_self)
        }
    }
}

fn return_type_mentions_param(
    output: &syn::ReturnType,
    params: &[String],
    include_self: bool,
) -> bool {
    match output {
        syn::ReturnType::Default => false,
        syn::ReturnType::Type(_, ty) => type_mentions_param(ty, params, include_self),
    }
}

fn bounds_mention_param(
    bounds: &syn::punctuated::Punctuated<syn::TypeParamBound, syn::Token![+]>,
    params: &[String],
    include_self: bool,
) -> bool {
    bounds.iter().any(|bound| match bound {
        syn::TypeParamBound::Trait(tb) => path_mentions_param(None, &tb.path, params, include_self),
        syn::TypeParamBound::Verbatim(ts) => {
            tokens_mention_unqualified(ts.clone(), params, include_self)
        }
        _ => false,
    })
}

fn type_mentions_param(ty: &Type, params: &[String], include_self: bool) -> bool {
    match ty {
        Type::Path(tp) => path_mentions_param(tp.qself.as_ref(), &tp.path, params, include_self),
        Type::Array(arr) => {
            type_mentions_param(&arr.elem, params, include_self)
                || expr_mentions_param(&arr.len, params, include_self)
        }
        Type::Slice(slice) => type_mentions_param(&slice.elem, params, include_self),
        Type::Tuple(tuple) => tuple
            .elems
            .iter()
            .any(|elem| type_mentions_param(elem, params, include_self)),
        Type::Reference(r) => type_mentions_param(&r.elem, params, include_self),
        Type::Ptr(p) => type_mentions_param(&p.elem, params, include_self),
        Type::Paren(p) => type_mentions_param(&p.elem, params, include_self),
        Type::Group(g) => type_mentions_param(&g.elem, params, include_self),
        Type::FnPtr(f) => {
            f.inputs
                .iter()
                .any(|arg| type_mentions_param(&arg.ty, params, include_self))
                || return_type_mentions_param(&f.output, params, include_self)
        }
        Type::TraitObject(t) => bounds_mention_param(&t.bounds, params, include_self),
        Type::ImplTrait(t) => bounds_mention_param(&t.bounds, params, include_self),
        Type::Macro(m) => tokens_mention_unqualified(m.mac.tokens.clone(), params, include_self),
        Type::Verbatim(ts) => tokens_mention_unqualified(ts.clone(), params, include_self),
        Type::Never(_) | Type::Infer(_) => false,
        _ => tokens_mention_unqualified(ty.to_token_stream(), params, include_self),
    }
}

fn expr_mentions_param(expr: &syn::Expr, params: &[String], include_self: bool) -> bool {
    match expr {
        syn::Expr::Path(ep) => {
            path_mentions_param(ep.qself.as_ref(), &ep.path, params, include_self)
        }
        syn::Expr::Binary(b) => {
            expr_mentions_param(&b.left, params, include_self)
                || expr_mentions_param(&b.right, params, include_self)
        }
        syn::Expr::Unary(u) => expr_mentions_param(&u.expr, params, include_self),
        syn::Expr::Paren(p) => expr_mentions_param(&p.expr, params, include_self),
        syn::Expr::Group(g) => expr_mentions_param(&g.expr, params, include_self),
        syn::Expr::Cast(c) => {
            expr_mentions_param(&c.expr, params, include_self)
                || type_mentions_param(&c.ty, params, include_self)
        }
        syn::Expr::Call(c) => {
            expr_mentions_param(&c.func, params, include_self)
                || c.args
                    .iter()
                    .any(|arg| expr_mentions_param(arg, params, include_self))
        }
        syn::Expr::Field(f) => expr_mentions_param(&f.base, params, include_self),
        syn::Expr::Index(i) => {
            expr_mentions_param(&i.expr, params, include_self)
                || expr_mentions_param(&i.index, params, include_self)
        }
        syn::Expr::Reference(r) => expr_mentions_param(&r.expr, params, include_self),
        syn::Expr::Tuple(t) => t
            .elems
            .iter()
            .any(|elem| expr_mentions_param(elem, params, include_self)),
        syn::Expr::Lit(_) => false,
        syn::Expr::Macro(m) => {
            tokens_mention_unqualified(m.mac.tokens.clone(), params, include_self)
        }
        syn::Expr::Verbatim(ts) => tokens_mention_unqualified(ts.clone(), params, include_self),
        _ => tokens_mention_unqualified(expr.to_token_stream(), params, include_self),
    }
}

/// Scans raw tokens (used for macro invocations and `Expr::Verbatim` const
/// generic blocks when `syn`'s `full` feature is disabled), ignoring
/// identifiers immediately preceded by `::` or a standalone `.` (not `..`) so
/// qualified paths like `wire::N` do not match a parameter named `N`.
fn tokens_mention_unqualified(tokens: TokenStream, params: &[String], include_self: bool) -> bool {
    let mut after_member_or_path = false;
    let mut prev_colon = false;
    let mut prev_dot = false;
    for token in tokens {
        match token {
            TokenTree::Ident(ident) => {
                let qualified = after_member_or_path;
                after_member_or_path = false;
                prev_colon = false;
                prev_dot = false;
                if !qualified && is_param_ident(&ident, params, include_self) {
                    return true;
                }
            }
            TokenTree::Group(group) => {
                after_member_or_path = false;
                prev_colon = false;
                prev_dot = false;
                if tokens_mention_unqualified(group.stream(), params, include_self) {
                    return true;
                }
            }
            TokenTree::Punct(p) => match p.as_char() {
                '.' => {
                    after_member_or_path = !prev_dot && p.spacing() == Spacing::Alone;
                    prev_dot = true;
                    prev_colon = false;
                }
                ':' if prev_colon => {
                    after_member_or_path = true;
                    prev_colon = false;
                    prev_dot = false;
                }
                ':' => {
                    prev_colon = p.spacing() == Spacing::Joint;
                    after_member_or_path = false;
                    prev_dot = false;
                }
                _ => {
                    after_member_or_path = false;
                    prev_colon = false;
                    prev_dot = false;
                }
            },
            TokenTree::Literal(_) => {
                after_member_or_path = false;
                prev_colon = false;
                prev_dot = false;
            }
        }
    }
    false
}

/// Emits a compile-time warning for every unknown attribute value. Stable
/// Rust has no warning API for procedural macros, so each warning is the
/// `deprecated` lint on a use, spanned at the attribute, of an item whose
/// deprecation note explains the fallback.
fn warn_unknown(warnings: &mut Vec<TokenStream>, declared: &Declared, owner: &str) {
    for unknown in &declared.unknown {
        let note = format!(
            "libo11y: `{}` is not a protection, so `{owner}` fails closed to redact. Use one of \
             mask, redact, omit, confidential or secret",
            unknown.text,
        );
        warnings.push(warning(unknown.span, &note));
    }
}

fn warning(span: Span, note: &str) -> TokenStream {
    let item = Ident::new("UnknownO11yAttribute", span);
    quote_spanned! {span=>
        const _: () = {
            #[deprecated(note = #note)]
            struct UnknownO11yAttribute;
            let _ = #item;
        };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn expand(input: &DeriveInput) -> String {
        derive(input, &parse_quote!(::libo11y_redact))
            .unwrap()
            .to_string()
    }

    #[test]
    fn bounds_only_parameters_of_rendered_fields() {
        let out = expand(&parse_quote! {
            struct Creds<T, U> {
                #[o11y(secret)]
                token: T,
                user: Vec<U>,
            }
        });
        assert!(
            out.contains("Vec < U > : :: libo11y_redact :: Redact"),
            "{out}"
        );
        assert!(!out.contains("T : :: libo11y_redact :: Redact"), "{out}");
    }

    #[test]
    fn self_referential_field_types_are_not_bound() {
        let out = expand(&parse_quote! {
            struct Node<T> {
                val: T,
                next: Option<Box<Node<T>>>,
                kids: Vec<Self>,
            }
        });
        assert!(out.contains("T : :: libo11y_redact :: Redact"), "{out}");
        assert!(!out.contains("Node < T > > > :"), "{out}");
        assert!(!out.contains("Vec < Self > :"), "{out}");
    }

    #[test]
    fn generic_fields_render_through_redact_alone() {
        let out = expand(&parse_quote! {
            struct Pair<T> {
                generic: Wrap<T>,
                plain: String,
            }
        });
        assert!(
            out.contains(":: libo11y_redact :: Redact :: redact (__o11y_f0 , __o11y_field_floor)"),
            "{out}"
        );
        assert!(
            out.contains(":: libo11y_redact :: __private :: Probe (__o11y_f1)"),
            "{out}"
        );
        assert!(!out.contains("Probe (__o11y_f0)"), "{out}");
    }

    #[test]
    fn const_generic_fields_are_bound_and_render_through_redact() {
        let out = expand(&parse_quote! {
            struct Event<const N: usize> {
                payload: Payload<N>,
                plain: String,
            }
        });
        assert!(
            out.contains("Payload < N > : :: libo11y_redact :: Redact"),
            "{out}"
        );
        assert!(
            out.contains(":: libo11y_redact :: Redact :: redact (__o11y_f0 , __o11y_field_floor)"),
            "{out}"
        );
        assert!(!out.contains("Probe (__o11y_f0)"), "{out}");
        assert!(
            out.contains(":: libo11y_redact :: __private :: Probe (__o11y_f1)"),
            "{out}"
        );

        let rec = expand(&parse_quote! {
            struct ConstNode<T, const N: usize> {
                val: T,
                #[o11y(recursive)]
                next: ConstLink<T, N>,
            }
        });
        assert!(rec.contains("T : :: libo11y_redact :: Redact"), "{rec}");
        assert!(!rec.contains("N : :: libo11y_redact :: Redact"), "{rec}");
        assert!(!rec.contains("ConstLink"), "{rec}");

        // Qualified concrete paths sharing a parameter's name stay on Probe
        // and receive no Redact bound.
        let qualified = expand(&parse_quote! {
            struct Mixed<T, const N: usize> {
                concrete_const: wire::N,
                concrete_type: wire::T,
                concrete_arr: [u8; wire::N],
                generic_payload: Payload<N>,
                generic_arr: [u8; N + 1],
            }
        });
        assert!(!qualified.contains("wire :: N :"), "{qualified}");
        assert!(!qualified.contains("wire :: T :"), "{qualified}");
        assert!(qualified.contains("Probe (__o11y_f0)"), "{qualified}");
        assert!(qualified.contains("Probe (__o11y_f1)"), "{qualified}");
        assert!(qualified.contains("Probe (__o11y_f2)"), "{qualified}");
        assert!(
            qualified.contains("Payload < N > : :: libo11y_redact :: Redact"),
            "{qualified}"
        );
        assert!(
            qualified.contains("[u8 ; N + 1] : :: libo11y_redact :: Redact"),
            "{qualified}"
        );
        assert!(!qualified.contains("Probe (__o11y_f3)"), "{qualified}");
        assert!(!qualified.contains("Probe (__o11y_f4)"), "{qualified}");

        // Function pointer parameter names matching N stay concrete; GAT args
        // and range/colon macro/verbatim tokens distinguish parameters accurately.
        let edge = expand(&parse_quote! {
            struct Edge<T, const N: usize> {
                fn_param_name: fn(N: usize) -> u8,
                gat_arg: Box<dyn Lending<Item<T> = u32>>,
                range_macro: my_ty!(0..N),
                colon_qualified: my_ty!(x: ::N),
            }
        });
        assert!(edge.contains("Probe (__o11y_f0)"), "{edge}");
        assert!(!edge.contains("fn (N : usize)"), "{edge}");
        assert!(!edge.contains("Probe (__o11y_f1)"), "{edge}");
        assert!(
            edge.contains("Box < dyn Lending < Item < T > = u32 > > : :: libo11y_redact :: Redact"),
            "{edge}"
        );
        assert!(!edge.contains("Probe (__o11y_f2)"), "{edge}");
        assert!(edge.contains("Probe (__o11y_f3)"), "{edge}");
    }

    #[test]
    fn raw_identifier_generic_parameters_are_normalized() {
        // Raw-identifier spellings (r#T, r#N, r#Node) match their unraw
        // declarations and vice versa without falling back to Probe or
        // emitting self-recursive or const-parameter bounds.
        let raw_ref = expand(&parse_quote! {
            struct RawNode<T, const N: usize> {
                wrapped: Wrap<r#T>,
                payload: Payload<r#N>,
                next: Option<Box<r#RawNode<r#T, r#N>>>,
                #[o11y(recursive)]
                alias: ConstLink<r#T, r#N>,
            }
        });
        assert!(
            raw_ref.contains("Wrap < r#T > : :: libo11y_redact :: Redact"),
            "{raw_ref}"
        );
        assert!(
            raw_ref.contains("Payload < r#N > : :: libo11y_redact :: Redact"),
            "{raw_ref}"
        );
        assert!(
            raw_ref.contains("r#T : :: libo11y_redact :: Redact"),
            "{raw_ref}"
        );
        assert!(
            !raw_ref.contains("r#N : :: libo11y_redact :: Redact"),
            "{raw_ref}"
        );
        assert!(
            !raw_ref.contains("RawNode < r#T , r#N > > > :"),
            "{raw_ref}"
        );
        assert!(!raw_ref.contains("Probe (__o11y_f0)"), "{raw_ref}");
        assert!(!raw_ref.contains("Probe (__o11y_f1)"), "{raw_ref}");

        let raw_decl = expand(&parse_quote! {
            struct RawDecl<r#T, const r#N: usize> {
                wrapped: Wrap<T>,
                payload: Payload<N>,
            }
        });
        assert!(
            raw_decl.contains("Wrap < T > : :: libo11y_redact :: Redact"),
            "{raw_decl}"
        );
        assert!(
            raw_decl.contains("Payload < N > : :: libo11y_redact :: Redact"),
            "{raw_decl}"
        );
        assert!(!raw_decl.contains("Probe (__o11y_f0)"), "{raw_decl}");
        assert!(!raw_decl.contains("Probe (__o11y_f1)"), "{raw_decl}");

        let raw_kw = expand(&parse_quote! {
            struct r#type<r#match> {
                wrapped: Wrap<r#match>,
                next: Option<Box<r#type<r#match>>>,
            }
        });
        assert!(
            raw_kw.contains("Wrap < r#match > : :: libo11y_redact :: Redact"),
            "{raw_kw}"
        );
        assert!(!raw_kw.contains("r#type < r#match > > > :"), "{raw_kw}");
    }

    #[test]
    fn same_named_paths_outside_the_module_are_bound() {
        let out = expand(&parse_quote! {
            struct Node<T> {
                foreign: crate::other::Node<T>,
                parent: super::Node<T>,
                local: Option<Box<self::Node<T>>>,
            }
        });
        assert!(
            out.contains("crate :: other :: Node < T > : :: libo11y_redact :: Redact"),
            "{out}"
        );
        assert!(
            out.contains("super :: Node < T > : :: libo11y_redact :: Redact"),
            "{out}"
        );
        assert!(!out.contains("self :: Node < T > > > :"), "{out}");
    }

    #[test]
    fn recursive_fields_skip_qualified_self_paths_and_bound_their_parts() {
        let out = expand(&parse_quote! {
            struct Trie<K, V> {
                #[o11y(recursive)]
                up: Option<Box<crate::trie::Trie<K, V>>>,
                #[o11y(recursive)]
                kids: BTreeMap<K, Child<K, V>>,
            }
        });
        assert!(!out.contains("Trie < K , V > > > :"), "{out}");
        assert!(!out.contains("Child < K , V > :"), "{out}");
        assert!(!out.contains("BTreeMap < K"), "{out}");
        assert!(out.contains("K : :: libo11y_redact :: Redact"), "{out}");
        assert!(out.contains("V : :: libo11y_redact :: Redact"), "{out}");
    }
    #[test]
    fn enum_records_pass_through_the_floor() {
        let out = expand(&parse_quote! {
            enum Tier {
                Gold,
            }
        });
        assert!(
            out.contains(":: libo11y_redact :: Protected :: at_floor (:: libo11y_redact :: Protected :: Record"),
            "{out}"
        );
    }

    #[test]
    fn omitted_fields_are_never_bound() {
        let out = expand(&parse_quote! {
            struct Payment {
                #[o11y(omit)]
                pin: String,
                merchant: String,
            }
        });
        assert!(!out.contains("pin"), "{out}");
        assert!(out.contains("\"merchant\""), "{out}");
    }

    #[test]
    fn unknown_attribute_emits_a_deprecation_warning() {
        let out = expand(&parse_quote! {
            struct Bad {
                #[o11y(encrypt)]
                field: String,
            }
        });
        assert!(out.contains("deprecated"), "{out}");
        assert!(out.contains("Bad.field"), "{out}");
    }

    #[test]
    fn crate_override_changes_every_path() {
        let out = expand(&parse_quote! {
            #[o11y(crate = "libo11y::redact")]
            struct Holder {
                name: String,
            }
        });
        assert!(out.contains("libo11y :: redact :: Redact"), "{out}");
        assert!(!out.contains("libo11y_redact"), "{out}");
    }

    #[test]
    fn unions_are_rejected() {
        let input: DeriveInput = parse_quote! {
            union Bits {
                a: u32,
                b: f32,
            }
        };
        let err = derive(&input, &parse_quote!(::libo11y_redact)).unwrap_err();
        assert!(err.to_string().contains("union"), "{err}");
    }
}
