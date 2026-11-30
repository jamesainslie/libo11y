using System.Collections;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Libo11y;

/// <summary>Specifies how capture-time redaction represents a field or property.</summary>
public enum RedactAction
{
    /// <summary>Masks the value.</summary>
    Mask,
    /// <summary>Replaces the value with the redaction marker.</summary>
    Redact,
    /// <summary>Leaves the member out of the captured representation.</summary>
    Omit,
}

/// <summary>Applies capture-time protection to a public field or property.</summary>
[AttributeUsage(AttributeTargets.Property | AttributeTargets.Field)]
public sealed class O11yRedactAttribute : Attribute
{
    /// <summary>Gets the protection selected for this member.</summary>
    public RedactAction Action { get; }

    /// <summary>Creates an annotation from a redaction action.</summary>
    public O11yRedactAttribute(RedactAction action)
    {
        Action = Enum.IsDefined(action) ? action : RedactAction.Redact;
    }

    /// <summary>Creates an annotation from a tag. Unrecognized tags select redaction.</summary>
    public O11yRedactAttribute(string? tag)
    {
        Action = O11yRedact.ParseTag(tag);
    }
}

/// <summary>Supplies a representation suitable for telemetry and serialization.</summary>
public interface IRedactableValue
{
    /// <summary>Returns the protected representation.</summary>
    object? AsRedacted();
}

/// <summary>Wraps a value and renders it as the redaction marker in telemetry, text, and JSON.</summary>
/// <typeparam name="T">The wrapped value type.</typeparam>
/// <param name="value">The sensitive value.</param>
[JsonConverter(typeof(RedactableJsonConverterFactory))]
public readonly struct Secret<T>(T value) : IRedactableValue, IEquatable<Secret<T>>
{
    private readonly T _value = value;

    /// <summary>Returns the original sensitive value.</summary>
    public T Reveal() => _value;
    /// <inheritdoc/>
    public object AsRedacted() => O11yRedact.RedactedLiteral;
    /// <summary>Returns the redaction marker.</summary>
    public override string ToString() => O11yRedact.RedactedLiteral;
    /// <summary>Compares the wrapped values for equality.</summary>
    public bool Equals(Secret<T> other) => EqualityComparer<T>.Default.Equals(_value, other._value);
    /// <inheritdoc/>
    public override bool Equals(object? obj) => obj is Secret<T> other && Equals(other);
    /// <inheritdoc/>
    public override int GetHashCode() => EqualityComparer<T>.Default.GetHashCode(_value!);
}

/// <summary>Wraps a value and uses its masked representation in telemetry, text, and JSON.</summary>
/// <typeparam name="T">The wrapped value type.</typeparam>
/// <param name="value">The sensitive value.</param>
[JsonConverter(typeof(RedactableJsonConverterFactory))]
public readonly struct Masked<T>(T value) : IRedactableValue, IEquatable<Masked<T>>
{
    private readonly T _value = value;

    /// <summary>Returns the original sensitive value.</summary>
    public T Reveal() => _value;
    /// <inheritdoc/>
    public object AsRedacted() => O11yRedact.RenderMasked(_value) ?? "";
    /// <summary>Formats the masked representation.</summary>
    public override string ToString() => O11yRedact.RenderText(AsRedacted());
    /// <summary>Compares the wrapped values for equality.</summary>
    public bool Equals(Masked<T> other) => EqualityComparer<T>.Default.Equals(_value, other._value);
    /// <inheritdoc/>
    public override bool Equals(object? obj) => obj is Masked<T> other && Equals(other);
    /// <inheritdoc/>
    public override int GetHashCode() => EqualityComparer<T>.Default.GetHashCode(_value!);
}

/// <summary>Wraps an annotated object so formatting and JSON serialization both apply redaction.</summary>
/// <param name="value">The object to project with capture-time redaction.</param>
[JsonConverter(typeof(RedactableJsonConverterFactory))]
public sealed class RedactedValue(object? value) : IRedactableValue
{
    internal object? Value => value;

    /// <inheritdoc/>
    public object? AsRedacted() => O11yRedact.Render(value);
    /// <summary>Formats the redacted representation.</summary>
    public override string ToString() => O11yRedact.RenderText(AsRedacted());
}

internal sealed class RedactableJsonConverterFactory : JsonConverterFactory
{
    public override bool CanConvert(Type typeToConvert) =>
        typeof(IRedactableValue).IsAssignableFrom(typeToConvert);

    public override JsonConverter CreateConverter(Type typeToConvert, JsonSerializerOptions options)
    {
        var converterType = typeof(RedactableJsonConverter<>).MakeGenericType(typeToConvert);
        return (JsonConverter)Activator.CreateInstance(converterType)!;
    }

    private sealed class RedactableJsonConverter<TValue> : JsonConverter<TValue> where TValue : IRedactableValue
    {
        public override TValue Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) =>
            throw new NotSupportedException("Deserializing redacted wrapper types is not supported.");

        public override void Write(Utf8JsonWriter writer, TValue value, JsonSerializerOptions options) =>
            JsonSerializer.Serialize(writer, value.AsRedacted(), options);
    }
}

/// <summary>Renders values with capture-time protection applied.</summary>
public static class O11yRedact
{
    /// <summary>The text that replaces fully redacted values.</summary>
    public const string RedactedLiteral = "REDACTED";
    private const int MaxDepth = 32;
    private static readonly ConditionalWeakTable<Type, MemberPlan[]> MemberPlans = new();
    private static readonly ConditionalWeakTable<Type, TypeProtection> TypePlans = new();

    /// <summary>Returns one <c>X</c> for each Unicode scalar in the input.</summary>
    public static string MaskString(string value)
    {
        int count = 0;
        foreach (var _ in value.EnumerateRunes()) count++;
        return new string('X', count);
    }

    /// <summary>Resolves a redaction tag case-insensitively. Unknown tags select redaction.</summary>
    public static RedactAction ParseTag(string? tag) => tag?.ToLowerInvariant() switch
    {
        "mask" or "confidential" => RedactAction.Mask,
        "redact" or "secret" => RedactAction.Redact,
        "omit" => RedactAction.Omit,
        _ => RedactAction.Redact,
    };

    /// <summary>Checks whether the type has an annotated public field or property.</summary>
    public static bool HasRedactAttributes(Type type) =>
        Members(type).Any(member => member.Action is not null);

    /// <summary>Tests whether the value's shape can contain capture-time protection.</summary>
    public static bool IsRedactable(object? value) =>
        value is IRedactableValue || (value is not null && TypePlans.GetValue(value.GetType(),
            static type => new TypeProtection(MayContainProtection(type, [], 0))).Possible);

    /// <summary>Projects the public data of a value with capture-time protection applied.</summary>
    public static object? Render(object? value) => new Walk().Render(value, null, 0);

    internal static object? RenderMasked(object? value) => new Walk().Render(value, RedactAction.Mask, 0);

    internal static string RenderText(object? value) => value is string text ? text : JsonSerializer.Serialize(value);

    internal static object? ProtectIfNeeded(object? value, bool inspectCollections = true)
    {
        if (value is not IRedactableValue && value is IEnumerable && !inspectCollections) return value;
        if (!IsRedactable(value)) return value;
        var walk = new Walk();
        var rendered = walk.Render(value, null, 0);
        return walk.Protected ? rendered : value;
    }

    private sealed record TypeProtection(bool Possible);

    private sealed record MemberPlan(MemberInfo Member, Type ValueType, RedactAction? Action)
    {
        public object? GetValue(object instance) => Member switch
        {
            PropertyInfo property => property.GetValue(instance),
            FieldInfo field => field.GetValue(instance),
            _ => throw new InvalidOperationException(),
        };
    }

    private static MemberPlan[] Members(Type type) => MemberPlans.GetValue(type, static value =>
    {
        const BindingFlags publicMembers = BindingFlags.Public | BindingFlags.Instance | BindingFlags.DeclaredOnly;
        var plans = new Dictionary<string, MemberPlan>(StringComparer.Ordinal);
        for (Type? current = value; current is not null; current = current.BaseType)
        {
            foreach (var member in current.GetMembers(publicMembers))
            {
                Type? memberType = member switch
                {
                    PropertyInfo { GetMethod.IsPublic: true } property when property.GetIndexParameters().Length == 0 =>
                        property.PropertyType,
                    FieldInfo field => field.FieldType,
                    _ => null,
                };
                if (memberType is null) continue;
                var action = member.GetCustomAttribute<O11yRedactAttribute>(inherit: false)?.Action;
                if (plans.TryGetValue(member.Name, out var existing))
                {
                    plans[member.Name] = existing with { Action = Strictest(existing.Action, action) };
                }
                else
                {
                    plans.Add(member.Name, new MemberPlan(member, memberType, action));
                }
            }
        }
        return [.. plans.Values];
    });

    private static RedactAction? Strictest(RedactAction? first, RedactAction? second) =>
        first is { } action && (second is null || action > second.Value) ? first : second;

    private static bool MayContainProtection(Type type, HashSet<Type> seen, int depth)
    {
        if (IsScalar(type)) return false;
        if (typeof(IRedactableValue).IsAssignableFrom(type) || type == typeof(object) || type.IsInterface || type.IsAbstract)
            return true;
        if (depth >= MaxDepth) return true;
        if (!seen.Add(type)) return false;

        bool CouldCarryProtection(Type memberType) => !IsScalar(memberType)
            && ((!memberType.IsValueType && !memberType.IsSealed) || MayContainProtection(memberType, seen, depth + 1));

        try
        {
            if (type.IsArray) return CouldCarryProtection(type.GetElementType()!);
            if (typeof(IEnumerable).IsAssignableFrom(type))
            {
                var elementTypes = type.GetInterfaces()
                    .Where(iface => iface.IsGenericType && iface.GetGenericTypeDefinition() == typeof(IEnumerable<>))
                    .Select(iface => iface.GetGenericArguments()[0]).ToArray();
                if (elementTypes.Length == 0 || elementTypes.Any(CouldCarryProtection)) return true;
            }
            return Members(type).Any(member => member.Action is not null || CouldCarryProtection(member.ValueType));
        }
        finally
        {
            seen.Remove(type);
        }
    }

    private static bool IsScalar(Type type) => type.IsPrimitive || type.IsEnum
        || type == typeof(string) || type == typeof(decimal) || type == typeof(byte[])
        || type == typeof(DateTime) || type == typeof(DateTimeOffset) || type == typeof(DateOnly)
        || type == typeof(TimeOnly) || type == typeof(TimeSpan) || type == typeof(Guid) || type == typeof(Version);

    private sealed class Walk
    {
        private readonly HashSet<object> _active = new(ReferenceEqualityComparer.Instance);
        private int _remaining = Internal.PiiTokenizer.MaxCompositeNodes;
        public bool Protected { get; private set; }

        public object? Render(object? value, RedactAction? floor, int depth)
        {
            if (_remaining <= 0 || depth > MaxDepth) return Redacted();
            _remaining--;
            if (floor == RedactAction.Redact) return Redacted();
            if (value is null) return null;
            if (value is IRedactableValue protectedValue && value is not RedactedValue)
            {
                Protected = true;
                try { return protectedValue.AsRedacted(); }
                catch { return Redacted(); }
            }
            if (IsScalar(value.GetType()))
            {
                if (floor is null) return NormalizeScalar(value);
                Protected = true;
                return value is byte[] bytes ? new string('X', bytes.Length)
                    : MaskString(Convert.ToString(value, CultureInfo.InvariantCulture) ?? "");
            }

            if (!_active.Add(value)) return Redacted();
            try
            {
                if (value is RedactedValue wrapper)
                {
                    Protected = true;
                    return Render(wrapper.Value, floor, depth + 1);
                }
                if (value is IDictionary map) return RenderMap(map, floor, depth);
                if (value is IEnumerable sequence)
                {
                    var list = new List<object?>();
                    foreach (object? item in sequence)
                    {
                        if (!CanContinue()) break;
                        list.Add(Render(item, floor, depth + 1));
                    }
                    return list;
                }

                var result = new Dictionary<string, object?>(StringComparer.Ordinal);
                foreach (var member in Members(value.GetType()))
                {
                    if (!CanContinue()) break;
                    _remaining--;
                    var action = Strictest(member.Action, floor);
                    if (action == RedactAction.Omit)
                    {
                        Protected = true;
                        continue;
                    }
                    if (action == RedactAction.Redact)
                    {
                        result[member.Member.Name] = Redacted();
                        continue;
                    }
                    try { result[member.Member.Name] = Render(member.GetValue(value), action, depth + 1); }
                    catch { result[member.Member.Name] = Redacted(); }
                }
                return result;
            }
            catch
            {
                return Redacted();
            }
            finally
            {
                _active.Remove(value);
            }
        }

        private object RenderMap(IDictionary map, RedactAction? floor, int depth)
        {
            var entries = new List<KeyValuePair<object?, object?>>();
            bool plainKeys = floor is null;
            foreach (DictionaryEntry entry in map)
            {
                if (!CanContinue()) break;
                plainKeys &= entry.Key is string;
                entries.Add(new(Render(entry.Key, floor, depth + 1), Render(entry.Value, floor, depth + 1)));
            }
            if (!plainKeys)
            {
                return entries.Select(entry => new Dictionary<string, object?>(StringComparer.Ordinal)
                {
                    ["key"] = entry.Key,
                    ["value"] = entry.Value,
                }).ToList();
            }
            var result = new Dictionary<string, object?>(StringComparer.Ordinal);
            foreach (var entry in entries)
            {
                if (entry.Key is string key && !result.TryAdd(key, entry.Value)) result[key] = Redacted();
            }
            return result;
        }

        private bool CanContinue()
        {
            if (_remaining > 0) return true;
            Protected = true;
            return false;
        }

        private string Redacted()
        {
            Protected = true;
            return RedactedLiteral;
        }

        private static object NormalizeScalar(object value) => value switch
        {
            float number when !float.IsFinite(number) => number.ToString(CultureInfo.InvariantCulture),
            double number when !double.IsFinite(number) => number.ToString(CultureInfo.InvariantCulture),
            _ => value,
        };
    }
}
