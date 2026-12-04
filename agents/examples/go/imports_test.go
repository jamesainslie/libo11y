package goexamples_test

// The import paths the Go skill shows. The core package is the module root.

// snippet:begin go-imports
import (
	o11y "github.com/libo11y/libo11y/go"
	"github.com/libo11y/libo11y/go/o11yhttp"
	"github.com/libo11y/libo11y/go/o11ytest" // tests only
)

// snippet:end go-imports

// Each import is used, so a wrong path or name fails the build.
var (
	_ = o11y.Setup
	_ = o11yhttp.NewHandler
	_ = o11ytest.Start
)
