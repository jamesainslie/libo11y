using Xunit;

namespace Libo11y.Tests;

public sealed class PublicApiTests
{
    [Fact]
    public void CoreAssembly_DoesNotExportTypesFromTheInternalNamespace()
    {
        Assert.DoesNotContain(typeof(O11y).Assembly.GetExportedTypes(),
            type => type.Namespace == "Libo11y.Internal");
    }

    [Theory]
    [InlineData(typeof(O11y), "ResetGlobalForTesting")]
    [InlineData(typeof(Telemetry), "Policy")]
    public void CoreTypes_DoNotExposeImplementationOrTestMembers(Type type, string member)
    {
        Assert.Empty(type.GetMember(member));
    }

    [Fact]
    public void HermeticEnvironment_IsAnImmutableEmptyMap()
    {
        Assert.Empty(O11yEnv.Hermetic);
        if (O11yEnv.Hermetic is IDictionary<string, string> dictionary)
        {
            Assert.Throws<NotSupportedException>(dictionary.Clear);
        }
    }
}
