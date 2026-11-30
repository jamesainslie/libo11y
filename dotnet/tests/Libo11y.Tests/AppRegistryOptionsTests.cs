using Libo11y.Spec;
using Libo11y.Testing;
using Xunit;

namespace Libo11y.Tests;

public sealed class AppRegistryOptionsTests
{
    private static string Registry(string name) => $$"""
        schema: libo11y.app-registry/v1
        namespace: {{name}}
        attributes:
          {{name}}.credential: {type: string, sensitivity: secret, cardinality: unbounded}
        """;

    [Fact]
    public void Setup_AppliesFileAndInlineRegistriesTogether()
    {
        var directory = Directory.CreateTempSubdirectory("libo11y-registry-");
        try
        {
            string path = Path.Combine(directory.FullName, "file.yaml");
            File.WriteAllText(path, Registry("filereg"));

            using var recorder = new O11yRecorder(options =>
            {
                options.AppRegistryFiles = [path];
                options.AppRegistryYaml = [Registry("inlinereg")];
                options.ResourceAttributes["filereg.credential"] = "from-file";
                options.ResourceAttributes["inlinereg.credential"] = "from-inline";
            });

            Assert.DoesNotContain("filereg.credential", recorder.Telemetry.ResourceAttributes.Keys);
            Assert.DoesNotContain("inlinereg.credential", recorder.Telemetry.ResourceAttributes.Keys);
        }
        finally
        {
            directory.Delete(recursive: true);
        }
    }

    [Theory]
    [InlineData("missing.yaml", typeof(FileNotFoundException))]
    [InlineData("absent/missing.yaml", typeof(DirectoryNotFoundException))]
    [InlineData("", typeof(UnauthorizedAccessException))]
    public void Setup_ReportsFileReadErrorsAsInvalidRegistries(string name, Type expectedError)
    {
        var directory = Directory.CreateTempSubdirectory("libo11y-registry-");
        try
        {
            string path = Path.Combine(directory.FullName, name.Replace('/', Path.DirectorySeparatorChar));
            var error = Assert.Throws<InvalidAppRegistryException>(() =>
                new O11yRecorder(options => options.AppRegistryFiles = [path]));

            Assert.IsType(expectedError, error.InnerException);
            Assert.Contains(path, error.Message);
        }
        finally
        {
            directory.Delete(recursive: true);
        }
    }

    [Fact]
    public void Setup_ReportsPermissionErrorsFromLegacyFileInputs()
    {
        if (OperatingSystem.IsWindows()) return;
        var directory = Directory.CreateTempSubdirectory("libo11y-registry-");
        try
        {
            string path = Path.Combine(directory.FullName, "unreadable.yaml");
            File.WriteAllText(path, Registry("filereg"));
            File.SetUnixFileMode(path, UnixFileMode.None);
            try
            {
                using var file = File.OpenRead(path);
                // An elevated process can still read this fixture.
                return;
            }
            catch (UnauthorizedAccessException)
            {
            }

            var error = Assert.Throws<InvalidAppRegistryException>(() =>
                new O11yRecorder(options => options.AppRegistries = [path]));

            Assert.IsType<UnauthorizedAccessException>(error.InnerException);
            Assert.Contains(path, error.Message);
        }
        finally
        {
            directory.Delete(recursive: true);
        }
    }

    [Fact]
    public void Setup_TreatsInlineInputAsYamlEvenWhenItNamesAnExistingFile()
    {
        var directory = Directory.CreateTempSubdirectory("libo11y-registry-");
        try
        {
            string path = Path.Combine(directory.FullName, "valid.yaml");
            File.WriteAllText(path, Registry("filereg"));

            var error = Assert.Throws<InvalidAppRegistryException>(() =>
                new O11yRecorder(options => options.AppRegistryYaml = [path]));

            Assert.IsType<AppRegistryParseException>(error.InnerException);
        }
        finally
        {
            directory.Delete(recursive: true);
        }
    }

    [Fact]
    public void Setup_RejectsDuplicateNamespacesAcrossRegistryInputKinds()
    {
        var directory = Directory.CreateTempSubdirectory("libo11y-registry-");
        try
        {
            string path = Path.Combine(directory.FullName, "file.yaml");
            File.WriteAllText(path, Registry("duplicate"));

            var error = Assert.Throws<InvalidAppRegistryException>(() =>
                new O11yRecorder(options =>
                {
                    options.AppRegistryFiles = [path];
                    options.AppRegistryYaml = [Registry("duplicate")];
                }));

            Assert.Contains("duplicate namespace 'duplicate'", error.Message);
            Assert.Contains(path, error.Message);
            Assert.Contains("<inline>", error.Message);
        }
        finally
        {
            directory.Delete(recursive: true);
        }
    }
}
