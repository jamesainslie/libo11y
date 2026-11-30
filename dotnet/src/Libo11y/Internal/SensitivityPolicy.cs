using System.Collections;
using System.Collections.Frozen;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.Json;
using Libo11y.Spec;

namespace Libo11y.Internal;

internal enum PolicyAction
{
    Keep,
    Rewrite,
    Drop,
}

internal sealed class ViolationRecorder
{
    private readonly object _lock = new();
    private readonly List<(string Signal, string Rule)> _pending = [];
    private Action<string, string>? _sink;

    public void Attach(Action<string, string> sink)
    {
        List<(string, string)> toFlush;
        lock (_lock)
        {
            _sink = sink;
            toFlush = [.. _pending];
            _pending.Clear();
        }
        foreach (var (sig, rule) in toFlush)
        {
            sink(sig, rule);
        }
    }

    public void Record(string signal, string rule)
    {
        Action<string, string>? sink;
        lock (_lock)
        {
            sink = _sink;
            if (sink is null)
            {
                _pending.Add((signal, rule));
                return;
            }
        }
        sink(signal, rule);
    }
}

internal sealed class SensitivityPolicy
{
    private sealed class JsonLogArray : List<object?>
    {
        public JsonLogArray() { }

        public JsonLogArray(IEnumerable<object?> values) : base(values) { }

        // The OTLP SDK falls back to ToString for values it cannot encode as arrays.
        public override string ToString() => JsonSerializer.Serialize(this);
    }

    public const string RuleSecret = "secret_attribute";
    public const string RulePii = "pii_attribute";

    public PiiMode PiiMode { get; }
    private readonly byte[] _key;
    private readonly FrozenDictionary<string, Sensitivity> _appClasses;
    private readonly ViolationRecorder? _recorder;
    // Only strings produced by this policy for the same key can pass a later policy stage unchanged.
    private readonly ConditionalWeakTable<string, string>? _issuedTokens;
    private static readonly ConditionalWeakTable<Type, MapShape> MapShapes = new();

    private delegate IEnumerable<KeyValuePair<string, object?>> ReadMap(object value);
    private sealed record MapShape(ReadMap? Read);

    public static FrozenDictionary<string, Sensitivity> LoadAppRegistries(IReadOnlyList<string> sources) =>
        LoadAppRegistries(sources, [], []);

    internal static FrozenDictionary<string, Sensitivity> LoadAppRegistries(
        IReadOnlyList<string> legacySources,
        IReadOnlyList<string> files,
        IReadOnlyList<string> yaml)
    {
        if (legacySources.Count == 0 && files.Count == 0 && yaml.Count == 0)
        {
            return FrozenDictionary<string, Sensitivity>.Empty;
        }
        var byNs = new Dictionary<string, string>(StringComparer.Ordinal);
        var classes = new Dictionary<string, Sensitivity>(StringComparer.Ordinal);

        try
        {
            foreach (string source in legacySources)
            {
                Add(File.Exists(source) ? AppRegistryValidator.LoadFile(source) : LoadInline(source));
            }
            foreach (string file in files) Add(AppRegistryValidator.LoadFile(file));
            foreach (string document in yaml) Add(LoadInline(document));
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException
            or NotSupportedException or AppRegistryParseException or AppRegistryValidationException)
        {
            throw new InvalidAppRegistryException($"o11y: invalid application registry: {ex.Message}", ex);
        }
        return classes.ToFrozenDictionary();

        static CompiledAppRegistry LoadInline(string document) =>
            AppRegistryValidator.Compile(AppRegistryValidator.Parse(document), "<inline>");

        void Add(CompiledAppRegistry compiled)
        {
            string source = compiled.Source ?? "<inline>";
            if (byNs.TryGetValue(compiled.Namespace, out string? previous))
            {
                throw new InvalidAppRegistryException(
                    $"o11y: invalid application registry: duplicate namespace '{compiled.Namespace}' declared in {previous} and {source}");
            }
            byNs.Add(compiled.Namespace, source);
            foreach (var (k, v) in compiled.Classes)
            {
                classes[k] = v;
            }
        }
    }

    public SensitivityPolicy(
        PiiMode piiMode = PiiMode.Drop,
        byte[]? piiHashKey = null,
        FrozenDictionary<string, Sensitivity>? appClasses = null,
        ViolationRecorder? recorder = null)
    {
        if (piiMode == PiiMode.Hash && (piiHashKey is null || piiHashKey.Length < PiiTokenizer.MinPiiHashKeyLen))
        {
            throw new PiiHashKeyException();
        }
        PiiMode = piiMode;
        _key = piiMode == PiiMode.Hash ? piiHashKey!.ToArray() : [];
        _appClasses = appClasses ?? FrozenDictionary<string, Sensitivity>.Empty;
        _recorder = recorder;
        _issuedTokens = piiMode == PiiMode.Hash ? new() : null;
    }

    public Sensitivity? Lookup(string key)
    {
        if (SpecTables.SensitivityOf.TryGetValue(key, out var cls)) return cls;
        if (_appClasses.TryGetValue(key, out var appCls)) return appCls;
        return null;
    }

    public PolicyAction ActionFor(Sensitivity? cls)
    {
        if (cls == Sensitivity.Secret) return PolicyAction.Drop;
        if (cls == Sensitivity.Pii)
        {
            return PiiMode switch
            {
                PiiMode.Allow => PolicyAction.Keep,
                PiiMode.Hash => PolicyAction.Rewrite,
                _ => PolicyAction.Drop,
            };
        }
        return PolicyAction.Keep;
    }

    private PolicyAction Decide(string signal, string key, object? value)
    {
        var cls = Lookup(key);
        var act = ActionFor(cls);
        if (act == PolicyAction.Rewrite && value is string token && _issuedTokens is { } issued
            && issued.TryGetValue(token, out string? issuedKey) && key == issuedKey)
        {
            return PolicyAction.Keep;
        }
        if (act != PolicyAction.Keep && _recorder is not null)
        {
            _recorder.Record(signal, cls == Sensitivity.Secret ? RuleSecret : RulePii);
        }
        return act;
    }

    public bool MetricKeep(string key)
    {
        var cls = Lookup(key);
        if (cls == Sensitivity.Secret) return false;
        if (cls == Sensitivity.Pii) return PiiMode == PiiMode.Allow;
        return true;
    }

    private string Tokenize(string key, object? value)
    {
        string token = PiiTokenizer.Token(_key, value);
        _issuedTokens?.Add(token, key);
        return token;
    }

    public (Dictionary<string, object?> Attributes, bool Changed) ClassifyFlat(
        string signal,
        IEnumerable<KeyValuePair<string, object?>>? attrs)
    {
        var result = new Dictionary<string, object?>(StringComparer.Ordinal);
        if (attrs is null) return (result, false);
        bool changed = false;
        foreach (var (k, rawV) in attrs)
        {
            var act = Decide(signal, k, rawV);
            if (act == PolicyAction.Drop)
            {
                changed = true;
                continue;
            }

            object? value;
            try
            {
                value = O11yRedact.ProtectIfNeeded(rawV);
                if (act == PolicyAction.Rewrite) value = Tokenize(k, value);
            }
            catch
            {
                // Application values can throw during rendering. Omit the affected attribute.
                changed = true;
                continue;
            }

            if (act == PolicyAction.Rewrite || !ReferenceEquals(value, rawV)) changed = true;
            result[k] = value;
        }
        return (result, changed);
    }

    public KeyValuePair<string, object?>[] ClassifyMetricTags(ReadOnlySpan<KeyValuePair<string, object?>> tags)
    {
        if (tags.Length == 0) return [];
        var list = new List<KeyValuePair<string, object?>>(tags.Length);
        foreach (var kv in tags)
        {
            if (!MetricKeep(kv.Key)) continue;
            object? val = O11yRedact.ProtectIfNeeded(kv.Value);
            list.Add(new KeyValuePair<string, object?>(kv.Key, val));
        }
        return [.. list];
    }

    public Dictionary<string, object?> ClassifyLogAttributes(
        IEnumerable<KeyValuePair<string, object?>> attrs,
        AttrReplacer? replacer = null)
    {
        int budget = PiiTokenizer.MaxCompositeNodes;
        var active = new HashSet<object>(ReferenceEqualityComparer.Instance);
        return WalkMap(attrs, [], 0, ref budget, active, replacer);
    }

    internal static Dictionary<string, object?> CopyLogAttributes(IEnumerable<KeyValuePair<string, object?>>? attributes)
    {
        var copy = new Dictionary<string, object?>(StringComparer.Ordinal);
        if (attributes is not null)
        {
            foreach (var (key, value) in attributes) copy[key] = CopyLogValue(value);
        }
        return copy;
    }

    // Copy the containers produced by classification and preserve their wire representations.
    internal static object? CopyLogValue(object? value) => value switch
    {
        byte[] bytes => bytes.ToArray(),
        Dictionary<string, object?> map => CopyLogAttributes(map),
        JsonLogArray array => new JsonLogArray(array.Select(CopyLogValue)),
        List<object?> list => list.Select(CopyLogValue).ToList(),
        object?[] array => Array.ConvertAll(array, CopyLogValue),
        _ => value,
    };

    private Dictionary<string, object?> WalkMap(
        IEnumerable<KeyValuePair<string, object?>> mapping,
        List<string> groups,
        int depth,
        ref int budget,
        HashSet<object> active,
        AttrReplacer? replacer)
    {
        var output = new Dictionary<string, object?>(StringComparer.Ordinal);
        using var entries = mapping.GetEnumerator();
        while (budget > 0 && entries.MoveNext())
        {
            budget--;
            var (rawKey, rawVal) = entries.Current;
            string k = rawKey;
            object? val = O11yRedact.ProtectIfNeeded(rawVal, inspectCollections: false);

            if (replacer is not null)
            {
                var replaced = replacer(groups, k, val);
                if (!replaced.HasValue) continue;
                k = replaced.Value.Key;
                val = replaced.Value.Value;
                if (string.IsNullOrEmpty(k)) continue;
            }

            string fullKey = groups.Count == 0 ? k : string.Join(".", groups) + "." + k;
            var act = Decide(Signal.Logs, fullKey, val);
            if (act == PolicyAction.Drop) continue;
            if (act == PolicyAction.Rewrite)
            {
                output[k] = Tokenize(fullKey, val);
                continue;
            }

            var nextGroups = new List<string>(groups.Count + 1);
            nextGroups.AddRange(groups);
            nextGroups.Add(k);
            output[k] = WalkValue(val, nextGroups, depth + 1, ref budget, active, replacer);
        }
        return output;
    }

    private object? WalkValue(
        object? value,
        List<string> groups,
        int depth,
        ref int budget,
        HashSet<object> active,
        AttrReplacer? replacer)
    {
        if (depth > PiiTokenizer.MaxCompositeDepth)
        {
            return PiiTokenizer.CanonicalTruncated;
        }
        if (value is null) return null;
        value = O11yRedact.ProtectIfNeeded(value, inspectCollections: false);
        bool isJsonArray = value is JsonElement { ValueKind: JsonValueKind.Array };
        if (value is JsonElement element) value = ReadJsonValue(element);
        if (value is null or bool or sbyte or byte or short or ushort or int or uint or long or ulong or float or double or decimal or string)
        {
            return value;
        }
        if (value is byte[] bytes) return bytes.ToArray();
        if (value is not IEnumerable sequence)
        {
            return value switch
            {
                DateTime instant => instant.ToString("O", CultureInfo.InvariantCulture),
                DateTimeOffset instant => instant.ToString("O", CultureInfo.InvariantCulture),
                DateOnly date => date.ToString("O", CultureInfo.InvariantCulture),
                TimeOnly time => time.ToString("O", CultureInfo.InvariantCulture),
                TimeSpan duration => duration.ToString("c", CultureInfo.InvariantCulture),
                _ => value.ToString(),
            };
        }

        if (budget == 0 || !active.Add(value)) return PiiTokenizer.CanonicalTruncated;
        try
        {
            if (value is IEnumerable<KeyValuePair<string, object?>> kvEnum)
            {
                return WalkMap(kvEnum, groups, depth, ref budget, active, replacer);
            }
            if (value is IDictionary dict)
            {
                return WalkMap(MapEntries(dict), groups, depth, ref budget, active, replacer);
            }
            // KeyValuePair is invariant in its value type. Preserve keys on typed maps
            // so each value reaches the dotted-key policy before any formatting.
            if (MapShapes.GetValue(value.GetType(), FindMapShape).Read is { } read)
            {
                return WalkMap(read(value), groups, depth, ref budget, active, replacer);
            }
            List<object?> list = isJsonArray ? new JsonLogArray() : [];
            var entries = sequence.GetEnumerator();
            using var disposable = entries as IDisposable;
            while (budget > 0 && entries.MoveNext())
            {
                budget--;
                list.Add(WalkValue(entries.Current, groups, depth + 1, ref budget, active, replacer));
            }
            return isJsonArray && list.All(item => item is null or string or bool or long or double)
                ? list.ToArray() : list;
        }
        finally
        {
            active.Remove(value);
        }
    }

    private static object? ReadJsonValue(JsonElement element) => element.ValueKind switch
    {
        JsonValueKind.Object => JsonEntries(element),
        JsonValueKind.Array => element.EnumerateArray(),
        JsonValueKind.String => element.GetString(),
        JsonValueKind.True => true,
        JsonValueKind.False => false,
        JsonValueKind.Number => ReadJsonNumber(element),
        _ => null,
    };

    private static object ReadJsonNumber(JsonElement element)
    {
        if (element.TryGetInt64(out long integer)) return integer;
        if (element.TryGetDouble(out double number) && double.IsFinite(number)) return number;
        return element.GetRawText();
    }

    private static IEnumerable<KeyValuePair<string, object?>> JsonEntries(JsonElement element)
    {
        foreach (var property in element.EnumerateObject())
            yield return new(property.Name, property.Value);
    }

    private static IEnumerable<KeyValuePair<string, object?>> MapEntries(IDictionary map)
    {
        foreach (DictionaryEntry entry in map)
        {
            yield return new(entry.Key?.ToString() ?? "", entry.Value);
        }
    }

    private static MapShape FindMapShape(Type type)
    {
        foreach (var contract in type.GetInterfaces())
        {
            if (!contract.IsGenericType || contract.GetGenericTypeDefinition() != typeof(IEnumerable<>)) continue;
            Type entryType = contract.GenericTypeArguments[0];
            if (!entryType.IsGenericType || entryType.GetGenericTypeDefinition() != typeof(KeyValuePair<,>)) continue;
            Type[] arguments = entryType.GenericTypeArguments;
            if (arguments[0] != typeof(string)) continue;

            var project = typeof(SensitivityPolicy).GetMethod(nameof(TypedMapEntries),
                BindingFlags.NonPublic | BindingFlags.Static)!;
            return new MapShape(project.MakeGenericMethod(arguments[1]).CreateDelegate<ReadMap>());
        }
        return new MapShape(Read: null);
    }

    private static IEnumerable<KeyValuePair<string, object?>> TypedMapEntries<T>(object value)
    {
        foreach (var (key, member) in (IEnumerable<KeyValuePair<string, T>>)value)
            yield return new(key, member);
    }
}
