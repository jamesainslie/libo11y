package o11yrum

import (
	"context"
	"fmt"
	"net/http"

	"go.opentelemetry.io/collector/pdata/plog/plogotlp"
	"go.opentelemetry.io/collector/pdata/ptrace/ptraceotlp"
	"google.golang.org/grpc"
)

// Batched gRPC exports send the members' encoded bytes as they are, so
// group commit never decodes and re-encodes the telemetry. The codec
// passes bytes through. Named "proto", it makes the call's content type
// application/grpc+proto, which OTLP servers accept as they accept a
// generated client's application/grpc.

// The OTLP export methods.
const (
	grpcTracesExport = "/opentelemetry.proto.collector.trace.v1.TraceService/Export"
	grpcLogsExport   = "/opentelemetry.proto.collector.logs.v1.LogsService/Export"
)

// rawMessage is an already-encoded protobuf message.
type rawMessage struct{ data []byte }

// rawCodec marshals and unmarshals rawMessage without looking inside.
type rawCodec struct{}

func (rawCodec) Name() string { return "proto" }

func (rawCodec) Marshal(v any) ([]byte, error) {
	m, ok := v.(*rawMessage)
	if !ok {
		return nil, fmt.Errorf("rawCodec cannot marshal %T", v)
	}
	return m.data, nil
}

func (rawCodec) Unmarshal(data []byte, v any) error {
	m, ok := v.(*rawMessage)
	if !ok {
		return fmt.Errorf("rawCodec cannot unmarshal into %T", v)
	}
	m.data = append(m.data[:0], data...)
	return nil
}

// sendGRPC sends one encoded export request over the sink's connection.
func (s *OTLPSink) sendGRPC(ctx context.Context, sig Signal, body []byte) (int64, error) {
	var method string
	switch sig {
	case SignalTraces:
		method = grpcTracesExport
	case SignalLogs:
		method = grpcLogsExport
	default:
		return 0, fmt.Errorf("signal %q is not exported", sig)
	}
	ctx, cancel := s.grpcContext(ctx)
	defer cancel()
	var resp rawMessage
	if err := s.conn.Invoke(ctx, method, &rawMessage{data: body}, &resp, grpc.ForceCodec(rawCodec{})); err != nil {
		return 0, classifyGRPCError(err)
	}
	return grpcRejected(sig, resp.data)
}

// grpcRejected reads the partial-success rejections from an encoded export
// response.
func grpcRejected(sig Signal, data []byte) (int64, error) {
	if len(data) == 0 {
		return 0, nil
	}
	switch sig {
	case SignalTraces:
		r := ptraceotlp.NewExportResponse()
		if r.UnmarshalProto(data) == nil {
			return r.PartialSuccess().RejectedSpans(), nil
		}
	case SignalLogs:
		r := plogotlp.NewExportResponse()
		if r.UnmarshalProto(data) == nil {
			return r.PartialSuccess().RejectedLogRecords(), nil
		}
	}
	// As for HTTP, the collector's text never reaches logs.
	return 0, &sinkRejectError{msg: "collector returned invalid OTLP response", status: http.StatusInternalServerError}
}
