import Foundation
import Testing
@testable import DolmetscherCore

private func registerAll(_ registry: TestRegistry) {
    registry.register("AppSettingsTests", "testDefaultsMatchWindowsDefaults", factory: { AppSettingsTests() }) { instance in
        try await instance.testDefaultsMatchWindowsDefaults()
    }
    registry.register("AppSettingsTests", "testClampBoundsAndInvalidValues", factory: { AppSettingsTests() }) { instance in
        try await instance.testClampBoundsAndInvalidValues()
    }
    registry.register("AppSettingsTests", "testSaveLoadRoundTripAndAtomicPersistence", factory: { AppSettingsTests() }) { instance in
        try await instance.testSaveLoadRoundTripAndAtomicPersistence()
    }
    registry.register("AppSettingsTests", "testLoadMissingOrCorruptReturnsDefaults", factory: { AppSettingsTests() }) { instance in
        try await instance.testLoadMissingOrCorruptReturnsDefaults()
    }
    registry.register("AppSettingsTests", "testDecodePartialJSONFillsDefaults", factory: { AppSettingsTests() }) { instance in
        try await instance.testDecodePartialJSONFillsDefaults()
    }
    registry.register("AppSettingsTests", "testDefaultPathsAreByApplicationSupport", factory: { AppSettingsTests() }) { instance in
        try await instance.testDefaultPathsAreByApplicationSupport()
    }
    registry.register("DiscordProcessFinderTests", "testProcessListParserHandlesSpacesInPaths", factory: { DiscordProcessFinderTests() }) { instance in
        try await instance.testProcessListParserHandlesSpacesInPaths()
    }
    registry.register("DiscordProcessFinderTests", "testFinderSelectsDiscordRootAndOnlyItsTree", factory: { DiscordProcessFinderTests() }) { instance in
        try await instance.testFinderSelectsDiscordRootAndOnlyItsTree()
    }
    registry.register("DiscordProcessFinderTests", "testFinderReturnsNilWhenDiscordNotRunning", factory: { DiscordProcessFinderTests() }) { instance in
        try await instance.testFinderReturnsNilWhenDiscordNotRunning()
    }
    registry.register("DiscordProcessFinderTests", "testFinderChoosesRootWhenParentHappensToMatch", factory: { DiscordProcessFinderTests() }) { instance in
        try await instance.testFinderChoosesRootWhenParentHappensToMatch()
    }
    registry.register("AudioCaptureTests", "testAudioChunkRMS", factory: { AudioCaptureTests() }) { instance in
        try await instance.testAudioChunkRMS()
    }
    registry.register("AudioCaptureTests", "testChunkAssemblerProducesFixed100msChunks", factory: { AudioCaptureTests() }) { instance in
        try await instance.testChunkAssemblerProducesFixed100msChunks()
    }
    registry.register("AudioCaptureTests", "testFloat32Stereo48kConversionTo16kMono", factory: { AudioCaptureTests() }) { instance in
        try await instance.testFloat32Stereo48kConversionTo16kMono()
    }
    registry.register("AudioCaptureTests", "testInt16StereoConversionAndEmptyHandling", factory: { AudioCaptureTests() }) { instance in
        try await instance.testInt16StereoConversionAndEmptyHandling()
    }
    registry.register("AudioCaptureTests", "testCoreAudioErrorMappingAndMessages", factory: { AudioCaptureTests() }) { instance in
        try await instance.testCoreAudioErrorMappingAndMessages()
    }
    registry.register("AudioCaptureTests", "testCaptureTargetsOnlyDiscordTreeAndPropagatesPermissionDenial", factory: { AudioCaptureTests() }) { instance in
        try await instance.testCaptureTargetsOnlyDiscordTreeAndPropagatesPermissionDenial()
    }
    registry.register("CredentialAndBudgetTests", "testInMemoryCredentialStoreNormalizesAndDeletes", factory: { CredentialAndBudgetTests() }) { instance in
        try await instance.testInMemoryCredentialStoreNormalizesAndDeletes()
    }
    registry.register("CredentialAndBudgetTests", "testKeychainCredentialStoreRoundTrip", factory: { CredentialAndBudgetTests() }) { instance in
        try await instance.testKeychainCredentialStoreRoundTrip()
    }
    registry.register("CredentialAndBudgetTests", "testCredentialTargetsAndCLIValues", factory: { CredentialAndBudgetTests() }) { instance in
        try await instance.testCredentialTargetsAndCLIValues()
    }
    registry.register("CredentialAndBudgetTests", "testSavedSettingsFileNeverContainsSecrets", factory: { CredentialAndBudgetTests() }) { instance in
        try await instance.testSavedSettingsFileNeverContainsSecrets()
    }
    registry.register("CredentialAndBudgetTests", "testBudgetAudioAccountingAndLimitCallback", factory: { CredentialAndBudgetTests() }) { instance in
        try await instance.testBudgetAudioAccountingAndLimitCallback()
    }
    registry.register("CredentialAndBudgetTests", "testBudgetTranslationRatesAndConfigUpdate", factory: { CredentialAndBudgetTests() }) { instance in
        try await instance.testBudgetTranslationRatesAndConfigUpdate()
    }
    registry.register("CredentialAndBudgetTests", "testBudgetLimitTriggeredByTranslation", factory: { CredentialAndBudgetTests() }) { instance in
        try await instance.testBudgetLimitTriggeredByTranslation()
    }
    registry.register("CredentialAndBudgetTests", "testSingleInstanceLockRejectsSecondHolderAndReleases", factory: { CredentialAndBudgetTests() }) { instance in
        try await instance.testSingleInstanceLockRejectsSecondHolderAndReleases()
    }
    registry.register("PipelineCoordinatorTests", "testEndToEndPipelineWithAudioFixtureAndMockProviders", factory: { PipelineCoordinatorTests() }) { instance in
        try await instance.testEndToEndPipelineWithAudioFixtureAndMockProviders()
    }
    registry.register("PipelineCoordinatorTests", "testSpeechGatingDoesNotOpenSttOnSilence", factory: { PipelineCoordinatorTests() }) { instance in
        try await instance.testSpeechGatingDoesNotOpenSttOnSilence()
    }
    registry.register("PipelineCoordinatorTests", "testStandbyClosesSttSessionAfterConfiguredSilence", factory: { PipelineCoordinatorTests() }) { instance in
        try await instance.testStandbyClosesSttSessionAfterConfiguredSilence()
    }
    registry.register("PipelineCoordinatorTests", "testBudgetCapStopsPipelineAtLimitReached", factory: { PipelineCoordinatorTests() }) { instance in
        try await instance.testBudgetCapStopsPipelineAtLimitReached()
    }
    registry.register("PipelineCoordinatorTests", "testFatalSttErrorSetsErrorStateAndSubtitle", factory: { PipelineCoordinatorTests() }) { instance in
        try await instance.testFatalSttErrorSetsErrorStateAndSubtitle()
    }
    registry.register("PipelineCoordinatorTests", "testPipelineUsesConfiguredSourceAndTargetLanguages", factory: { PipelineCoordinatorTests() }) { instance in
        try await instance.testPipelineUsesConfiguredSourceAndTargetLanguages()
    }
    registry.register("SttClientTests", "testDeepgramRequestBuilder", factory: { SttClientTests() }) { instance in
        try await instance.testDeepgramRequestBuilder()
    }
    registry.register("SttClientTests", "testDeepgramStreamParserPartialCommittedAndErrors", factory: { SttClientTests() }) { instance in
        try await instance.testDeepgramStreamParserPartialCommittedAndErrors()
    }
    registry.register("SttClientTests", "testDeepgramClientStreamsAudioAndEmitsTranscripts", factory: { SttClientTests() }) { instance in
        try await instance.testDeepgramClientStreamsAudioAndEmitsTranscripts()
    }
    registry.register("SttClientTests", "testDeepgramErrorClassification", factory: { SttClientTests() }) { instance in
        try await instance.testDeepgramErrorClassification()
    }
    registry.register("SttClientTests", "testGroqWavAndMultipartRequestBuilder", factory: { SttClientTests() }) { instance in
        try await instance.testGroqWavAndMultipartRequestBuilder()
    }
    registry.register("SttClientTests", "testGroqClientTranscribesSpeechAndSilence", factory: { SttClientTests() }) { instance in
        try await instance.testGroqClientTranscribesSpeechAndSilence()
    }
    registry.register("SttClientTests", "testGroqMissingKeyReportsFatalAuthError", factory: { SttClientTests() }) { instance in
        try await instance.testGroqMissingKeyReportsFatalAuthError()
    }
    registry.register("SttClientTests", "testGroqHTTP401IsFatal", factory: { SttClientTests() }) { instance in
        try await instance.testGroqHTTP401IsFatal()
    }
    registry.register("SttClientTests", "testElevenLabsRequestBuilder", factory: { SttClientTests() }) { instance in
        try await instance.testElevenLabsRequestBuilder()
    }
    registry.register("SttClientTests", "testElevenLabsMessageParser", factory: { SttClientTests() }) { instance in
        try await instance.testElevenLabsMessageParser()
    }
    registry.register("SttClientTests", "testElevenLabsClientHandshakeAudioAndTranscripts", factory: { SttClientTests() }) { instance in
        try await instance.testElevenLabsClientHandshakeAudioAndTranscripts()
    }
    registry.register("SttClientTests", "testElevenLabsMissingKeyReportsFatalAuthError", factory: { SttClientTests() }) { instance in
        try await instance.testElevenLabsMissingKeyReportsFatalAuthError()
    }
    registry.register("TranslationServiceTests", "testMyMemorySuccessAndHTMLDecoding", factory: { TranslationServiceTests() }) { instance in
        try await instance.testMyMemorySuccessAndHTMLDecoding()
    }
    registry.register("TranslationServiceTests", "testGoogleFastParsesNestedArrayResponse", factory: { TranslationServiceTests() }) { instance in
        try await instance.testGoogleFastParsesNestedArrayResponse()
    }
    registry.register("TranslationServiceTests", "testGoogleFastFallsBackToMyMemoryOnFailure", factory: { TranslationServiceTests() }) { instance in
        try await instance.testGoogleFastFallsBackToMyMemoryOnFailure()
    }
    registry.register("TranslationServiceTests", "testGoogleFast429CooldownFallsBackDirectlyNextTime", factory: { TranslationServiceTests() }) { instance in
        try await instance.testGoogleFast429CooldownFallsBackDirectlyNextTime()
    }
    registry.register("TranslationServiceTests", "testGoogleCloudTranslationRequestAndMissingKey", factory: { TranslationServiceTests() }) { instance in
        try await instance.testGoogleCloudTranslationRequestAndMissingKey()
    }
    registry.register("TranslationServiceTests", "testDeepLFreeAndProEndpointsWithAuthHeader", factory: { TranslationServiceTests() }) { instance in
        try await instance.testDeepLFreeAndProEndpointsWithAuthHeader()
    }
    registry.register("TranslationServiceTests", "testDeepLMissingKey", factory: { TranslationServiceTests() }) { instance in
        try await instance.testDeepLMissingKey()
    }
    registry.register("TranslationServiceTests", "testOpenAIRequestAndResponse", factory: { TranslationServiceTests() }) { instance in
        try await instance.testOpenAIRequestAndResponse()
    }
    registry.register("TranslationServiceTests", "testProviderFactoryCacheAndClear", factory: { TranslationServiceTests() }) { instance in
        try await instance.testProviderFactoryCacheAndClear()
    }
    registry.register("TranslationServiceTests", "testHTMLDecoderHandlesNamedDecimalAndHexEntities", factory: { TranslationServiceTests() }) { instance in
        try await instance.testHTMLDecoderHandlesNamedDecimalAndHexEntities()
    }
}

@_cdecl("dolmetscher_run_registered_tests")
public func dolmetscherRunRegisteredTests() -> Int32 {
    var code: Int32 = 1
    let semaphore = DispatchSemaphore(value: 0)
    Task.detached {
        let registry = TestRegistry()
        registerAll(registry)
        code = await registry.runAll()
        semaphore.signal()
    }
    semaphore.wait()
    return code
}
