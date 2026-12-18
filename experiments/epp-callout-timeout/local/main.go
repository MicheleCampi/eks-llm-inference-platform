// fakeepp: a minimal ext_proc server that answers like the llm-d EPP when
// flow control refuses a queued request: it reads request headers and the
// whole body (full duplex), waits DELAY, then sends ImmediateResponse(429).
package main

import (
	"flag"
	"log"
	"net"
	"time"

	corev3 "github.com/envoyproxy/go-control-plane/envoy/config/core/v3"
	extproc "github.com/envoyproxy/go-control-plane/envoy/service/ext_proc/v3"
	typev3 "github.com/envoyproxy/go-control-plane/envoy/type/v3"
	"google.golang.org/grpc"
)

var delay = flag.Duration("delay", 10*time.Second, "wait after body EOS before the 429")

type srv struct{ extproc.UnimplementedExternalProcessorServer }

func (srv) Process(s extproc.ExternalProcessor_ProcessServer) error {
	t0 := time.Now()
	for {
		req, err := s.Recv()
		if err != nil {
			log.Printf("recv ended after %v: %v", time.Since(t0), err)
			return nil
		}
		switch v := req.Request.(type) {
		case *extproc.ProcessingRequest_RequestHeaders:
			log.Printf("headers eos=%v", v.RequestHeaders.EndOfStream)
		case *extproc.ProcessingRequest_RequestBody:
			if !v.RequestBody.EndOfStream {
				continue
			}
			log.Printf("body EOS after %v; holding %v", time.Since(t0), *delay)
			select {
			case <-time.After(*delay):
			case <-s.Context().Done():
				log.Printf("stream ctx done while queued after %v: %v", time.Since(t0), s.Context().Err())
				return s.Context().Err()
			}
			err := s.Send(&extproc.ProcessingResponse{Response: &extproc.ProcessingResponse_ImmediateResponse{
				ImmediateResponse: &extproc.ImmediateResponse{
					Status:  &typev3.HttpStatus{Code: typev3.StatusCode_TooManyRequests},
					Body:    []byte(`{"error":"request timed out in queue"}`),
					Headers: &extproc.HeaderMutation{SetHeaders: []*corev3.HeaderValueOption{{Header: &corev3.HeaderValue{Key: "x-fake-epp", RawValue: []byte("429")}}}},
				}}})
			log.Printf("sent 429 after %v err=%v", time.Since(t0), err)
			return nil
		default:
			log.Printf("other message %T", v)
		}
	}
}

func main() {
	flag.Parse()
	l, err := net.Listen("tcp", ":9002")
	if err != nil {
		log.Fatal(err)
	}
	g := grpc.NewServer()
	extproc.RegisterExternalProcessorServer(g, srv{})
	log.Fatal(g.Serve(l))
}
