import Foundation
import os
import XCTest

final class StreamingSessionTests: XCTestCase {
    func testDashScopeSentenceJoiningWorkspaceDomainsAndEphemeralSession() throws {
        // 1. ASCII word boundaries gain a single space while Chinese sentences stay seamless
        XCTAssertEqual(DashScopeLiveTranscribeSession.joinSegments(["Hello", "world"]), "Hello world")
        XCTAssertEqual(DashScopeLiveTranscribeSession.joinSegments(["OK.", "Next"]), "OK. Next")
        XCTAssertEqual(DashScopeLiveTranscribeSession.joinSegments(["明天下午两点", "我们去吃饭。"]), "明天下午两点我们去吃饭。")

        // 2. Workspace ID and regional MaaS domains normalize cleanly for both HTTP and WebSocket
        XCTAssertEqual(
            CloudDictationClient.normalizedDashScopeBaseURL("ws-abc123"),
            "https://ws-abc123.cn-beijing.maas.aliyuncs.com"
        )
        let wsWorkspaceURL = try DashScopeLiveTranscribeSession.webSocketURL(
            baseURL: "ws-abc123.ap-southeast-1.maas.aliyuncs.com",
            model: "qwen-audio-4-asr-streaming"
        )
        XCTAssertEqual(wsWorkspaceURL.absoluteString, "wss://ws-abc123.ap-southeast-1.maas.aliyuncs.com/api-ws/v1/inference")

        // International MaaS domain uses Singapore rate (¥0.000365/s vs Beijing ¥0.00025/s)
        let sgCost = ModelPricingEstimator.estimateStage(
            provider: .dashscope,
            baseURL: "https://ws-abc123.ap-southeast-1.maas.aliyuncs.com",
            model: "qwen-audio-4-asr-streaming",
            audioSeconds: 4.0,
            usage: nil,
            outputCharCount: 0
        )
        XCTAssertEqual(sgCost.cny, 4.0 * 0.000365, accuracy: 1e-9)

        // 3. Default session is ephemeral with zero disk cache or cookie persistence
        let cfg = VoketURLSessionFactory.sharedEphemeral.configuration
        XCTAssertNil(cfg.urlCache)
        XCTAssertNil(cfg.httpCookieStorage)
        XCTAssertFalse(cfg.httpShouldSetCookies)
    }

    func testDashScopeSentenceIDEventReplayDeduplication() {
        let live = DashScopeLiveTranscribeSession()
        let recorder = ThreadSafeTranscriptRecorder()
        live.onDisplayTextChanged = { text, isFinal in
            recorder.record(text: text, isFinal: isFinal)
        }

        func feed(_ json: String) {
            live.handleIncomingData(Data(json.utf8))
        }

        // Heartbeat is ignored cleanly
        feed(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"heartbeat":true}}}}"#)
        XCTAssertTrue(recorder.snapshot().isEmpty)

        // Sentence 1 interim -> committed final
        feed(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":1,"text":"Hello","stash":{"text":" wor"},"sentence_end":false}}}}"#)
        feed(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":1,"text":"Hello","sentence_end":true}}}}"#)

        // Late out-of-order non-final packet for already-committed sentence_id 1 MUST be dropped
        feed(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":1,"text":"Hel","sentence_end":false}}}}"#)

        // Sentence 2 committed with ASCII word-boundary spacing
        feed(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":2,"text":"world","sentence_end":true}}}}"#)

        // Duplicate sentence_end for sentence_id 2 updates in place without duplicating text
        feed(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":2,"text":"world!","sentence_end":true}}}}"#)

        let events = recorder.snapshot()
        XCTAssertEqual(events.count, 4)
        XCTAssertEqual(events[0].text, "Hello wor")
        XCTAssertFalse(events[0].isFinal)
        XCTAssertEqual(events[1].text, "Hello")
        XCTAssertTrue(events[1].isFinal)
        XCTAssertEqual(events[2].text, "Hello world")
        XCTAssertEqual(events[3].text, "Hello world!")
        XCTAssertEqual(live.currentTranscriptForTesting, "Hello world!")
    }

    func testStreamingSessionConcurrentRaceSafety() async {
        // Hammer both Gemini and DashScope sessions concurrently across 32 tasks (appendPCM + incoming frames + finish/cancel)
        for round in 0..<8 {
            let gemini = GeminiLiveTranscribeSession()
            let dash = DashScopeLiveTranscribeSession()
            let chunk = Data(repeating: 0x12, count: 1024)
            let geminiFrame = Data(#"{"serverContent":{"interimInputTranscription":{"text":"并发测试"}}}"#.utf8)
            let dashFrame = Data(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":1,"text":"并发测试","sentence_end":false}}}}"#.utf8)

            await withTaskGroup(of: Void.self) { group in
                for i in 0..<16 {
                    group.addTask {
                        gemini.appendPCM(chunk)
                        gemini.handleIncomingData(geminiFrame)
                        _ = gemini.isUsableForPrewarm
                        if i == round % 16 {
                            gemini.cancel()
                        }
                    }
                    group.addTask {
                        dash.appendPCM(chunk)
                        dash.handleIncomingData(dashFrame)
                        _ = dash.isUsableForPrewarm
                        if i == (round + 3) % 16 {
                            dash.cancel()
                        }
                    }
                }
                group.addTask {
                    _ = try? await gemini.finishAudioAndAwaitFinal(timeoutSeconds: 0.03)
                }
                group.addTask {
                    _ = try? await dash.finishAudioAndAwaitFinal(timeoutSeconds: 0.03)
                }
            }
            XCTAssertFalse(gemini.isUsableForPrewarm)
            XCTAssertFalse(dash.isUsableForPrewarm)
        }
    }

    func testLivePreviewTwoToneSegmentsForGeminiAndDashScope() {
        // 1. Pure LivePreviewSegments.split boundary handling
        XCTAssertEqual(
            LivePreviewSegments.split(stable: "明天开会", tentative: "明天开会，下午两点"),
            LivePreviewSegments(stable: "明天开会", tentative: "，下午两点")
        )
        XCTAssertEqual(
            LivePreviewSegments.split(stable: "Hello", tentative: "world"),
            LivePreviewSegments(stable: "Hello", tentative: " world")
        )
        XCTAssertEqual(
            LivePreviewSegments.split(stable: "今天不错", tentative: "不错"),
            LivePreviewSegments(stable: "今天不错", tentative: "")
        )

        // 2. Real DashScopeLiveTranscribeSession emits stable vs tentative segments across sentences
        let dash = DashScopeLiveTranscribeSession()
        let dashRecorded = OSAllocatedUnfairLock(initialState: [LivePreviewSegments]())
        dash.onPreviewSegmentsChanged = { seg in
            dashRecorded.withLock { $0.append(seg) }
        }
        dash.handleIncomingData(Data(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":1,"text":"明天","sentence_end":false}}}}"#.utf8))
        dash.handleIncomingData(Data(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":1,"text":"明天开会。","sentence_end":true}}}}"#.utf8))
        dash.handleIncomingData(Data(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":2,"text":"下午两点","sentence_end":false}}}}"#.utf8))
        dash.handleIncomingData(Data(#"{"header":{"event":"task-finished"}}"#.utf8))
        let dashSegs = dashRecorded.withLock { $0 }
        XCTAssertEqual(dashSegs, [
            LivePreviewSegments(stable: "", tentative: "明天"),
            LivePreviewSegments(stable: "明天开会。", tentative: ""),
            LivePreviewSegments(stable: "明天开会。", tentative: "下午两点"),
            LivePreviewSegments(stable: "明天开会。下午两点", tentative: ""),
        ])

        // 3. Real GeminiLiveTranscribeSession emits tentative interim vs settled finalTranscript
        let gemini = GeminiLiveTranscribeSession()
        let geminiRecorded = OSAllocatedUnfairLock(initialState: [LivePreviewSegments]())
        gemini.onPreviewSegmentsChanged = { seg in
            geminiRecorded.withLock { $0.append(seg) }
        }
        gemini.handleIncomingData(Data(#"{"serverContent":{"interimInputTranscription":{"text":"hello"}}}"#.utf8))
        gemini.handleIncomingData(Data(#"{"serverContent":{"inputTranscription":{"text":"Hello world."}}}"#.utf8))
        gemini.handleIncomingData(Data(#"{"serverContent":{"interimInputTranscription":{"text":"next"}}}"#.utf8))
        let geminiSegs = geminiRecorded.withLock { $0 }
        XCTAssertEqual(geminiSegs, [
            LivePreviewSegments(stable: "", tentative: "hello"),
            LivePreviewSegments(stable: "Hello world.", tentative: ""),
            LivePreviewSegments(stable: "Hello world.", tentative: " next"),
        ])
    }
}
