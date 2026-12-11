---
layout: post
title: "SSE vs. Action Cable for LLM Streaming in Rails"
date: 2026-12-11
description: "Streaming LLM replies from Rails over Server-Sent Events from inside Puma, compared with Action Cable on chunk order, CPU, and memory."
tags: [rails, ruby-llm, llm, sse, action-cable]
---

In the [OpenAI](https://developers.openai.com/api/reference/resources/chat) and [Anthropic](https://platform.claude.com/docs/en/build-with-claude/streaming) streaming APIs, the model's response arrives as Server-Sent Events: the server holds an HTTP response open and writes text chunks to it. The Vercel AI SDK and FastAPI streaming examples use the same format.

Rails apps usually do it differently: generation runs in an Active Job, and chunks reach the browser over Action Cable. The chat that RubyLLM generates works this way.

In this post I compare the two approaches: why Rails apps usually stream over Action Cable, what happens to chunk order, how to serve SSE from a Rails app without holding a Puma thread per stream, and what each option costs in CPU and memory under the same load.

## Why Rails streams over WebSocket

The built-in way to stream a response in Rails, `ActionController::Live`, holds a Puma thread for the entire stream, and an LLM response takes tens of seconds to write. So you cannot have more concurrent streams than threads in the pool.

Action Cable avoids this. When it receives a WebSocket upgrade request, it takes the socket from Puma with `rack.hijack`: Puma is no longer responsible for the connection, and the thread returns to the pool. The socket moves into a shared event loop that watches thousands of connections at once through `epoll` or `kqueue`. A thousand open connections cost a thousand file descriptors and a little memory, not a thousand threads.

That is why Rails apps run generation in a job and deliver chunks over Action Cable: it is the ready-made way in Rails to hold many long-lived connections without a thread for each one.

## Chunk order in Action Cable

This setup has a known problem: chunks sometimes arrive in the browser out of order. In Action Cable, a broadcast is not written to the socket by a single thread, but by whichever thread in the pool is free. Two chunks of the same stream can land on different threads, and the later one can be written first.

RubyLLM [works around this](https://rubyllm.com/rails-streaming/#message-ordering-issues): chunks are numbered, and the Stimulus controller in the generated chat puts them in order and drops duplicates.

In my measurements, Action Cable reordered chunks even when they were sent at a steady pace, one every 50 ms, and more often when chunks came in bursts. This is a property of the architecture, not a fluke.

<figure>
  <img src="/assets/images/posts/sse-vs-action-cable/03-reordering.svg" alt="Left, Action Cable: chunks 4 and 5 of one stream arrive from Redis almost together, the subscriber hands them to the thread pool, thread 1 takes chunk 4, thread 2 takes chunk 5 and writes to the socket first, and the browser receives 1 2 3 5 4. Right, SSE in Puma: one event loop thread writes chunks to the socket in Redis order, and the browser receives 1 2 3 4 5. Below, a real excerpt from an Action Cable measurement, one stream: 50 51 52 53 54 56 55 57 58 59.">
</figure>

## The SSE setup

`rack.hijack` is not exclusive to Action Cable. The same trick works for SSE.

<figure>
  <img src="/assets/images/posts/sse-vs-action-cable/01-architectures.svg" alt="Three pipelines from left to right, each with N sockets and N browsers. Action Cable: the job writes to Redis pub/sub, the Action Cable subscriber in the Puma process hands messages to a pool of 4 threads, and any pool thread writes to any socket; two threads write to socket 2, where order can break. SSE in Puma: the job runs XADD and PUBLISH in Redis, one event loop thread on nio4r holds all sockets and writes to them; a Puma thread only adds a new socket to the event loop through rack.hijack. SSE in a separate process without Rails (Falcon in the measurements): a hub on one Redis connection hands chunks to fibers, one fiber per socket; Puma with the app runs alongside and takes no part in delivery.">
</figure>

Generation stays in a job, just as in the Action Cable setup: the job survives a closed tab and, with workers running outside Puma, a web server restart. Only delivery changes.

A chat is made of messages, and a message is made of chunks. One stream is opened per chat and stays open as long as the page is: it carries the chunks of every reply, and each event says which message it belongs to. The thread stream in LangGraph Platform works the same way. The Vercel AI SDK opens a stream per reply, but there the stream is opened by the POST request that carries the user's message. Here generation runs in a job and the page connects on its own through `EventSource`, so one stream per chat fits better: one connection, one reconnect, and the several messages of an agent loop arrive over it without extra work.

Let's follow a chunk in chat 42. Every part knows the stream by the name `chat:42`: the job writes to Redis under this name, the browser requests it in the URL, and the event loop uses it to find the sockets.

**1. The page opens the stream.** When the chat page loads:

```js
const source = new EventSource("/sse/chats/42?after=<cursor>")
```

The browser sends a regular `GET`, and the server keeps the response open and appends events to it as they come.

**2. The middleware takes the socket.** The request reaches Puma, the middleware matches the path and takes the socket with `rack.hijack` (simplified):

```ruby
class SseMiddleware
  def call(env)
    chat_id = env["PATH_INFO"][%r{\A/sse/chats/(\d+)\z}, 1]
    return @app.call(env) unless chat_id

    io = env["rack.hijack"].call
    after = env["HTTP_LAST_EVENT_ID"] || Rack::Request.new(env).params["after"]
    EventLoop.instance.add(io, "chat:#{chat_id}", after:)
    [-1, {}, []]
  end
end
```

The event loop writes the response headers to the socket, subscribes to the `chat:42` channel if it is not subscribed yet, and records that socket `io` listens on this channel. Only then does it replay the log after the cursor, skipping live events the replay already covered, so no chunk falls between the replay and the subscription. The Puma thread is now free.

**3. The job publishes a chunk.** The user sent a message, and the job answers it through RubyLLM. Each chunk knows its message, `chunk.message`:

```ruby
class ChatResponseJob < ApplicationJob
  def perform(chat)
    stream = "chat:#{chat.id}"
    chat.complete do |chunk|
      next if chunk.content.blank?
      data = { message_id: chunk.message.id, text: chunk.content }.to_json
      id = redis.xadd("#{stream}:log", { data: })          # log: the chunk's position, used for replay
      redis.expire("#{stream}:log", 10.minutes)            # the log is only needed while the reply runs
      redis.publish(stream, "id: #{id}\ndata: #{data}\n\n")  # live stream: a ready SSE frame
    end
  end
end
```

`XADD` returns an entry ID such as `1733900000000-0`. It grows across all messages of the chat and serves as the chunk's position in the stream. The job builds the finished SSE frame right away, so nothing further down the path parses the chunk.

**4. The event loop writes to the sockets.** Redis delivers a message from the `chat:42` channel. The event loop finds the sockets of that channel and writes the frame to each one as is:

```ruby
class EventLoop
  # Called from the loop when the Redis subscription socket is ready to read
  # and holds a message from the channel stream.
  def broadcast(stream, frame)
    @clients[stream].each { |client| client.write(frame) }
  end
end
```

`client.write` does not block: it writes what the socket accepts with `write_nonblock` and keeps the rest in the client's buffer until the socket is writable again, so one slow client does not stall the loop.

**5. The browser renders.** The socket carries an HTTP response that the server keeps appending events to:

```
HTTP/1.1 200 OK
Content-Type: text/event-stream

id: 1733900000000-0
data: {"message_id":7,"text":"Hel"}

id: 1733900000012-0
data: {"message_id":7,"text":"lo"}
```

`EventSource` splits it into events, and the page appends the text to the matching message:

```js
source.onmessage = (e) => {
  const { message_id, text } = JSON.parse(e.data)
  messageElement(message_id).textContent += text   // finds #message_7 or creates it
}
```

If the connection drops, `EventSource` reconnects to the same URL and sends `Last-Event-ID`, the ID of the last event it received. The event loop replays the log after it, building frames from each entry's ID and its `data` field, again without parsing JSON. The ID runs across the whole chat, so a drop right between two replies loses nothing.

**History lives in the database, not in Redis.** RubyLLM stores finished messages in the messages table. The Redis log is needed only while a reply streams, so it is short-lived: the job gives it an expiry, for example 10 minutes after the last write. A user who opens the chat the next day gets a page rendered from the database, and by then the Redis log is gone. There is nothing to replay, the stream simply waits for the next reply, and its first chunk starts a new log.

The tricky moment is page load. If a reply is still running at that moment, its record in the database is empty: RubyLLM creates the message record before the first chunk and writes the text at the end. So when the page renders, it passes a cursor, the log position right before the first chunk of the running reply, and the event loop replays that reply in full. If no reply is running, the cursor is the end of the log. The page reads the cursor before it loads the messages from the database, so a reply that starts in between is replayed, not skipped. The cursor goes in the `after` parameter, because `EventSource` cannot send the `Last-Event-ID` header on its first connection. And if a page stays open longer than the log's lifetime and the cursor is older than the start of the log, the server sends a "reload messages" event, and the client fetches them from the database.

In this example, the URL holds the chat ID, and the middleware does not check permissions. In a real application, it must verify that the user has access to that chat, for example through a signed stream name, as `turbo_stream_from` does.

Order is preserved here by itself. A single thread, the event loop, writes to every socket, so chunks go out in the order they arrived from Redis. No client-side numbering, no reordering code. Across all measurements, neither SSE variant reordered a single chunk.

### SSE in a separate process

The same setup can move out of Puma into a separate process without Rails. The job, Redis and the browser stay the same; only the process that holds the sockets changes. Streaming then runs apart from the app and scales independently. You can write that process in anything: bare `async-http`, iodine, Go or Node. In the measurements it is Falcon: one fiber per client, no Rails.

## What the measurements showed

A design on paper does not tell you what it costs. A custom event loop inside Puma could turn out more expensive than Action Cable, and a separate process might not justify its extra memory. To have real numbers to go on, I ran all three variants on the same machine under the same load. A synthetic benchmark is no substitute for production, but it shows the order of magnitude and the gap between the options.

I measured delivery only. The chunks come not from a job talking to a real LLM, but from a synthetic chunk generator: it publishes chunks in the same format to Redis, with no job queue and no provider. Each stream gets 20 chunks per second for 20 seconds. All numbers are for a single server process; the rig is described at the end of the post.

| | Action Cable | SSE in Puma | SSE in a separate process (Falcon) |
|---|---:|---:|---:|
| Server CPU, 100 streams | 10.1–10.4 s | 2.9–3.0 s | 3.4–3.5 s |
| Server CPU, 1000 streams | delivery stopped¹ | 16.6–17.5 s | 19.7–20.1 s |
| Memory added per connection | ~29 KiB | ~68 KiB | ~37 KiB |
| Process memory with no connections | 125 MiB | 124 MiB | 45 MiB (plus Puma with the app) |

¹ The server took a whole core and could not keep up with the messages from Redis. In a rerun with Redis logging, the Redis output queue for the Action Cable subscriber grew to 32 MB, and Redis disconnected it at the default buffer limit for pub/sub clients (`client-output-buffer-limit pubsub`). The chunks already on their way arrived over the next few seconds, and then delivery stopped, even though the connections stayed open. None of the 1000 streams finished; 37–47% of the chunks arrived.

In this test, at 100 streams, SSE in Puma used about 3.5 times less server CPU time than Action Cable. Part of the difference is Action Cable itself: it decodes and encodes messages and routes them through thread pools, while my SSE code parses each chunk once and writes the same bytes to every socket. At 1000 streams, Action Cable fell behind, Redis dropped its subscription, and delivery stopped. Both SSE variants delivered every chunk. Their headroom differs: SSE in Puma used about 80% of a core with a p95 latency of about 90 ms, the separate process nearly the whole core with a p95 of about 0.5 s.

When idle, the separate process uses 45 MiB, but it runs alongside Puma with the app, not instead of it. Per connection, it uses more memory than Action Cable but less than SSE in Puma. Most of the extra memory for SSE in Puma is a Ruby 4.0 issue: on Linux, each socket read leaves a 64 KiB buffer until the next GC ([ruby/ruby#18353](https://github.com/ruby/ruby/pull/18353), approved, not yet merged).

## What to choose

**SSE in Puma** turned out to be the cheapest option and needs no extra process in the deployment. The price is your own delivery code (middleware, event loop, write buffers, Redis protocol parsing). In production, subscription authorization, keep-alive pings for proxies and metrics come on top. And the event loop shares the GVL with the app.

**SSE in a separate process** runs apart from Puma and scales independently. The price is one more process to deploy, and authentication has to work outside Rails. The numbers in the table and the code size (about 300 lines) are for Falcon, where the `async` library takes care of sockets and buffers. Another implementation will have different numbers, but the idea stays the same.

**Replay after a disconnect** comes from the Redis log, not from SSE itself. With the same log, you can build it over WebSocket too. SSE just makes it convenient: `EventSource` reconnects on its own and sends `Last-Event-ID` on its own. Replay works as long as the log exists; in the rig, it lives for five minutes after the reply ends.

| | Action Cable | SSE in Puma | SSE in a separate process |
|---|---|---|---|
| Chunk order | reordering possible | preserved | preserved |
| Separate process | no | no | yes |
| Your own code | client-side numbering and sorting | ~550 lines | ~300 lines |
| Replay after a disconnect | not out of the box | from the log | from the log |

In short: what lets Action Cable hold thousands of streams is `rack.hijack` and an event loop, not the WebSocket protocol itself. The same trick works for SSE, and in my test it came out cheaper and kept chunk order with no client-side code.

## How I measured and what I did not measure

- One 4-core VM, shared with neighbors. The server, Redis, the chunk generator and the measurement process are each pinned to their own core. Ruby 4.0 with YJIT, Puma 8.1 in a single process, no TLS and no proxy. The jemalloc allocator, as in the Dockerfile that Rails 8 generates.
- The Go load client runs on another machine and connects over the internet (RTT about 54 ms).
- I ran each configuration in the cost table three times. The order measurements ran once.
- Action Cable in the rig is a plain `stream_from` on the Redis adapter, without Turbo Streams or Solid Cable.
- Not measured: the impact of streaming on regular requests, deploys and restarts with open connections, HTTP/2 and the browser limit of 6 connections per domain over HTTP/1.1, proxy buffering (nginx and others), multiple Puma processes, and running against a real LLM.
