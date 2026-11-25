package platform

import (
	"strings"
	"time"

	"github.com/twmb/franz-go/pkg/kgo"
)

// Kafka 约定（M8，分析旁路；RabbitMQ 仍是业务主链路）：
//
//	主题 simple.order-events   key = 订单 id（同一订单的事件进入同一分区 → 分区内有序）
//	头   event-type / message-id（= outbox id = event_id，消费端去重键）/ created-at-ms / traceparent
//
// 客户端：franz-go（纯 Go，支持幂等生产者、消费组、KIP-848 新协议）
//
//	https://github.com/twmb/franz-go
//	https://pkg.go.dev/github.com/twmb/franz-go/pkg/kgo
//
// Kafka 语义：
//
//	幂等生产者（默认开启，acks=all）：单分区内不重复、不乱序 https://kafka.apache.org/documentation/#producerconfigs_enable.idempotence
//	消费组位移手动提交：处理并落库后再提交 → 至少一次 https://kafka.apache.org/documentation/#design_consumerposition
const OrderEventsTopic = "simple.order-events"

// KafkaBrokers 解析逗号分隔的 bootstrap 地址；为空表示未启用 Kafka。
func KafkaBrokers(s string) []string {
	var out []string
	for _, b := range strings.Split(s, ",") {
		if b = strings.TrimSpace(b); b != "" {
			out = append(out, b)
		}
	}
	return out
}

// KafkaCommonOpts 生产者 / 消费者共用的客户端参数。
func KafkaCommonOpts(brokers []string, clientID string) []kgo.Opt {
	return []kgo.Opt{
		kgo.SeedBrokers(brokers...),
		kgo.ClientID(clientID),
		kgo.DialTimeout(5 * time.Second),
		kgo.RequestTimeoutOverhead(5 * time.Second),
		kgo.RetryTimeout(15 * time.Second),
	}
}

// KafkaHeaderCarrier 让 OTel propagator 读写 Kafka 记录头（W3C traceparent 跨 Kafka 串联链路）。
type KafkaHeaderCarrier struct{ R *kgo.Record }

func (c KafkaHeaderCarrier) Get(k string) string {
	for _, h := range c.R.Headers {
		if h.Key == k {
			return string(h.Value)
		}
	}
	return ""
}

func (c KafkaHeaderCarrier) Set(k, v string) {
	for i, h := range c.R.Headers {
		if h.Key == k {
			c.R.Headers[i].Value = []byte(v)
			return
		}
	}
	c.R.Headers = append(c.R.Headers, kgo.RecordHeader{Key: k, Value: []byte(v)})
}

func (c KafkaHeaderCarrier) Keys() []string {
	ks := make([]string, 0, len(c.R.Headers))
	for _, h := range c.R.Headers {
		ks = append(ks, h.Key)
	}
	return ks
}
