import Testing
import Foundation
@testable import Cadence

@Suite @MainActor
struct HDEnvIsolationTests {

    @Test func twoLiveEnvsNeverShareModelsRootOrDefaults() async throws {
        let a = try HDReadingSessionTests.Env(installModels: true, enabled: true)
        let b = try HDReadingSessionTests.Env(installModels: true, enabled: false)

        let rootA = a.session.hdStore.rootDirectory
        let rootB = b.session.hdStore.rootDirectory
        #expect(rootA.standardizedFileURL != rootB.standardizedFileURL)
        #expect(a.session.hdStore.isInstalled)
        #expect(b.session.hdStore.isInstalled)
        #expect(a.settings.isEnabled)
        #expect(!b.settings.isEnabled)

        await a.tearDown()

        b.session.hdStore.refresh()
        #expect(FileManager.default.fileExists(atPath: rootB.path))
        #expect(b.session.hdStore.isInstalled)
        #expect(!b.settings.isEnabled)
        await b.tearDown()
    }

    @Test func manyEnvsBuiltTogetherAllKeepTheirModels() async throws {
        var envs: [HDReadingSessionTests.Env] = []
        for _ in 0..<6 { envs.append(try HDReadingSessionTests.Env(installModels: true, enabled: true)) }
        let roots = Set(envs.map { $0.session.hdStore.rootDirectory.standardizedFileURL })
        #expect(roots.count == envs.count)
        for env in envs {
            env.session.hdStore.refresh()
            #expect(env.session.hdStore.isInstalled)
        }
        for env in envs { await env.tearDown() }
    }

    @Test func fakeModelsAreRefusedAtTheRealRoot() throws {
        let real = HDVoiceModelStore.defaultRoot
        let existedBefore = FileManager.default.fileExists(atPath: real.path)
        #expect(throws: (any Error).self) { try HDReadingSessionTests.Env.writeFakeModels(into: real) }
        #expect(FileManager.default.fileExists(atPath: real.path) == existedBefore)
    }
}
