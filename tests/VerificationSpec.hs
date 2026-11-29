{-# LANGUAGE OverloadedStrings #-}

module VerificationSpec
  ( spec
  ) where

import qualified Data.Text as T
import qualified Data.Text.IO as TIO
import LetsRead.Chunker (computeShouldRotate)
import LetsRead.Memory (parseCombinedResponse)
import LetsRead.Prompts
  ( writeCurrentChunkFile
  , writeCurrentCriticPromptFile
  , writeCurrentFactCheckPromptFile
  , writeCurrentPromptFile
  , writeCurrentResearchPromptFile
  , writeCurrentScriptPromptFile
  , writeWrapupScriptPromptFile
  )
import LetsRead.Types
  ( SessionState (..)
  , StoryChunkRecord (..)
  , stripToolReceiptComments
  )
import LetsRead.Verification
  ( SubagentToolAudit (..)
  , auditFactCheckerClaims
  , auditReaderToolUsage
  , auditReaderToolUsageWithResearch
  , checkSubagentLogUsedSearchWeb
  , checkSubagentLogUsedVerificationTools
  , extractSubagentLogResponse
  , extractVerifiedResearchChunkRefs
  , isCompletionNoticeOnly
  , parseCriticAndFactSections
  , parseResearchNotesSection
  , parseToolReceiptTag
  , renderCriticFeedbackMarkdown
  , renderCurrentResearchMarkdown
  , resolveSubagentToolAudit
  , verifyAndFilterCriticFactBullets
  , verifyAndFilterResearchBullets
  )
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import Test.Hspec (Spec, describe, it)
import TestHarness
  ( assertBool
  , assertEq
  , baseDummyState
  , dummyChunk
  , normWs
  , withTempDir
  )

spec :: Spec
spec = describe "Verification & Sandbox Audits" $ do
  it "extracts tool telemetry from response headers and subagent logs" testRec2SandboxToolTelemetry
  it "audits rotation reads, callback citations, and fact-check receipts" testRec3CallbackAndFactCheckAudits
  it "verifies hidden script prompts, research receipts, and quarantine" testRec10HiddenScriptAndResearchVerification

testRec2SandboxToolTelemetry :: IO ()
testRec2SandboxToolTelemetry = withTempDir "rec2-sandbox" $ \tmp -> do
  assertEq
    "parseToolReceiptTag parses [SUBAGENT_DONE | ...] with [Tools: read_file(...), search_web]"
    (Just (True, ["current_chunk.md", "chunks/chunk_0002.md"], False))
    (parseToolReceiptTag "[SUBAGENT_DONE | Chunk 0005 | lets-read-blind-reader] wrote current_reader_response.md [Tools: read_file(current_chunk.md, chunks/chunk_0002.md), search_web(\"harbor lighthouse\")]")
  assertEq
    "parseToolReceiptTag parses [SUBAGENT_DONE | Chunk NNNN (Discuss) | ...] with [Tools: none]"
    (Just (False, [], False))
    (parseToolReceiptTag "[SUBAGENT_DONE | Chunk 0005 (Discuss) | lets-read-blind-reader] wrote current_discussion_response.md [Tools: none]")
  assertEq
    "parseToolReceiptTag parses <!-- TOOLS: ... --> comment"
    (Just (False, ["chunks/chunk_0003.md"], False))
    (parseToolReceiptTag "<!-- TOOLS: read_file(chunks/chunk_0003.md) -->\n=== COMMENTARY ===\nHello!")
  assertBool
    "isCompletionNoticeOnly recognizes [SUBAGENT_DONE | ...], [DRIVER_DONE | ...], [HOST_WAIT | ...], and defensive off-template 1-liners, while rejecting delimiter responses"
    ( isCompletionNoticeOnly "[SUBAGENT_DONE | Chunk 0005 | lets-read-prediction-judge] wrote current_judge_response.md"
        && isCompletionNoticeOnly "[DRIVER_DONE | Chunk 0005 | lets-read-interactive-driver] status=judged, entry_file=/sess/entries/chunk_0005.md"
        && isCompletionNoticeOnly "[HOST_WAIT | Chunk 0005 | judge | 2/3 idle | pending: lets-read-fact-checker]"
        && isCompletionNoticeOnly "Done: wrote current_judge_response.md"
        && not (isCompletionNoticeOnly "=== PREDICTION JUDGMENTS ===\n- **[Predicted Chunk 0001 -> ACTIVE]** Still open.")
    )

  let childId1 = "11111111-2222-3333-4444-555555555555"
      childLogDir1 = tmp </> "brain" </> childId1 </> ".system_generated" </> "logs"
      childLog1 = childLogDir1 </> "transcript.jsonl"
  createDirectoryIfMissing True childLogDir1
  TIO.writeFile
    childLog1
    ( T.unlines
        [ "{\"step_index\":0,\"type\":\"SYSTEM_MESSAGE\",\"content\":\"Read prompt\"}"
        , "{\"step_index\":1,\"type\":\"PLANNER_RESPONSE\",\"tool_calls\":[{\"name\":\"read_file\",\"args\":{\"Path\":\"\\\"/sess/current_discussion_prompt.md\\\"\"}},{\"name\":\"read_file\",\"args\":{\"Path\":\"\\\"/sess/chunks/chunk_0002.md\\\"\"}}]}"
        , "{\"step_index\":2,\"type\":\"PLANNER_RESPONSE\",\"content\":\"[SUBAGENT_DONE | Chunk 0002 (Discuss) | lets-read-blind-reader] wrote current_discussion_response.md [Tools: read_file(chunks/chunk_0002.md)]\"}"
        ]
    )
  v1 <- checkSubagentLogUsedVerificationTools childLog1
  s1 <- checkSubagentLogUsedSearchWeb childLog1
  assertEq "Tier 1 child transcript detects read_file on chunk_0002.md" (Just True) v1
  assertEq "Tier 1 child transcript detects no search_web" (Just False) s1

  let childIdPromptOnly = "11111111-2222-3333-4444-666666666666"
      childLogDirPO = tmp </> "brain" </> childIdPromptOnly </> ".system_generated" </> "logs"
      childLogPO = childLogDirPO </> "transcript.jsonl"
  createDirectoryIfMissing True childLogDirPO
  TIO.writeFile
    childLogPO
    ( T.unlines
        [ "{\"step_index\":0,\"type\":\"SYSTEM_MESSAGE\",\"content\":\"Read prompt\"}"
        , "{\"step_index\":1,\"type\":\"PLANNER_RESPONSE\",\"tool_calls\":[{\"name\":\"read_file\",\"args\":{\"Path\":\"\\\"/sess/current_discussion_prompt.md\\\"\"}}]}"
        ]
    )
  vPO <- checkSubagentLogUsedVerificationTools childLogPO
  assertEq "Tier 1 child transcript reading ONLY current_discussion_prompt.md -> Just False" (Just False) vPO

  let callerId = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
      unmountedChildA = "99999999-8888-7777-6666-555555555551"
      unmountedChildB = "99999999-8888-7777-6666-555555555552"
      unmountedChildC = "99999999-8888-7777-6666-555555555553"
      sandboxBrain = tmp </> "sandbox-brain"
      callerLogDir = sandboxBrain </> callerId </> ".system_generated" </> "logs"
      callerMsgDir = sandboxBrain </> callerId </> ".system_generated" </> "messages"
  createDirectoryIfMissing True callerLogDir
  createDirectoryIfMissing True callerMsgDir

  TIO.writeFile
    (callerLogDir </> "transcript.jsonl")
    ( T.unlines
        [ "{\"step_index\":10,\"type\":\"SYSTEM_MESSAGE\",\"created_at\":\"2026-11-17T10:00:01Z\",\"content\":\"<SYSTEM_MESSAGE>\\nSubagent "
            <> T.pack unmountedChildA
            <> " has gone idle. This was the subagent's most recent response: [SUBAGENT_DONE | Chunk 0004 (Discuss) | lets-read-blind-reader] wrote current_discussion_response.md [Tools: read_file(chunks/chunk_0004.md)]\\n</SYSTEM_MESSAGE>\"}"
        , "{\"step_index\":11,\"type\":\"SYSTEM_MESSAGE\",\"created_at\":\"2026-11-17T10:00:02Z\",\"content\":\"<SYSTEM_MESSAGE>\\nSubagent "
            <> T.pack unmountedChildB
            <> " has gone idle. This was the subagent's most recent response: [SUBAGENT_DONE | Chunk 0004 (Discuss) | lets-read-blind-reader] wrote current_discussion_response.md [Tools: none]\\n</SYSTEM_MESSAGE>\"}"
        ]
    )
  TIO.writeFile
    (callerMsgDir </> "msg1.json")
    ( "{\"sender\":\"system\",\"timestamp\":\"2026-11-17T10:00:05Z\",\"content\":\"Subagent "
        <> T.pack unmountedChildC
        <> " has gone idle. This was the subagent's most recent response: [SUBAGENT_DONE | Chunk 0004 | lets-read-fact-checker] wrote current_fact_check_response.md [Tools: read_file(current_chunk.md, memory.md), search_web]\"}"
    )

  let unmountedPathA = sandboxBrain </> unmountedChildA </> ".system_generated" </> "logs" </> "transcript.jsonl"
      unmountedPathB = sandboxBrain </> unmountedChildB </> ".system_generated" </> "logs" </> "transcript.jsonl"
      unmountedPathC = sandboxBrain </> unmountedChildC </> ".system_generated" </> "logs" </> "transcript.jsonl"
  vSandA <- checkSubagentLogUsedVerificationTools unmountedPathA
  sSandA <- checkSubagentLogUsedSearchWeb unmountedPathA
  vSandB <- checkSubagentLogUsedVerificationTools unmountedPathB
  sSandC <- checkSubagentLogUsedSearchWeb unmountedPathC
  mExtractedNotice <- extractSubagentLogResponse unmountedPathA
  assertEq "Tier 2 sandbox parent transcript resolves [Tools: read_file(...)] -> Just True" (Just True) vSandA
  assertEq "Tier 2 sandbox parent transcript resolves no search_web -> Just False" (Just False) sSandA
  assertEq "Tier 2 sandbox parent transcript resolves [Tools: none] -> Just False" (Just False) vSandB
  assertEq "Tier 2 sandbox parent system message resolves search_web -> Just True" (Just True) sSandC
  assertEq "Completion notice with [Tools: ...] is not mistaken for full response body" Nothing mExtractedNotice

  let rawRespWithTools =
        T.unlines
          [ "<!-- TOOLS: read_file(chunks/chunk_0001.md), search_web(\"harbor\") -->"
          , "=== COMMENTARY ==="
          , "Checked the harbor chart and verified!"
          ]
  auditHdr <- resolveSubagentToolAudit Nothing (Just rawRespWithTools)
  assertEq "Tier 2 response header source" "response_header" (staSource auditHdr)
  assertEq "Tier 2 response header usedVerificationTools" (Just True) (staUsedVerificationTools auditHdr)
  assertEq "Tier 2 response header usedSearchWeb" (Just True) (staUsedSearchWeb auditHdr)
  auditHdrBeatsStaleParent <- resolveSubagentToolAudit (Just unmountedPathB) (Just rawRespWithTools)
  assertEq
    "Fresh response_header <!-- TOOLS: ... --> takes precedence over stale parent_log [Tools: none]"
    ("response_header", Just True, ["chunks/chunk_0001.md"])
    (staSource auditHdrBeatsStaleParent, staUsedSearchWeb auditHdrBeatsStaleParent, staReadFiles auditHdrBeatsStaleParent)
  let (_, parsedComm, _, _, _) = parseCombinedResponse rawRespWithTools
  assertEq "parseCombinedResponse strips <!-- TOOLS: ... --> cleanly" "Checked the harbor chart and verified!" parsedComm
  assertBool "stripToolReceiptComments removes comment line" (not ("TOOLS:" `T.isInfixOf` stripToolReceiptComments rawRespWithTools))

testRec3CallbackAndFactCheckAudits :: IO ()
testRec3CallbackAndFactCheckAudits = withTempDir "rec3-callbacks" $ \tmp -> do
  let priorRecs =
        [ StoryChunkRecord i i ("Chap " <> T.pack (show i)) 1 1 ["Harbor"] "Summary."
        | i <- [1 .. 6]
        ]
      stRot = (baseDummyState 12) {stCurrentIndex = 7, stStoryRecords = priorRecs}
      chk7 = dummyChunk 7 7 1 1
  assertBool "Chunk 7 triggers computeShouldRotate" (computeShouldRotate priorRecs chk7)
  promptPath <- writeCurrentPromptFile tmp stRot chk7
  promptTxt <- TIO.readFile promptPath
  let promptNorm = normWs promptTxt
  assertBool
    "Rotated reader prompt highlights mandatory chunks/chunk_0006.md and all three by_chronology.md reads"
    ( "chunks/chunk_0006.md" `T.isInfixOf` promptNorm
        && "chunks/by_chronology.md" `T.isInfixOf` promptNorm
        && "entries/by_chronology.md" `T.isInfixOf` promptNorm
        && "predictions/by_chronology.md" `T.isInfixOf` promptNorm
        && "BEFORE" `T.isInfixOf` promptNorm
    )
  assertBool
    "Reader prompt warns never to rely on memory.md or index summaries alone and not to force callbacks"
    ( "never rely on `memory.md` or index summaries alone" `T.isInfixOf` promptNorm
        && "never force callbacks" `T.isInfixOf` promptNorm
    )

  p1Path <- writeCurrentPromptFile tmp ((baseDummyState 12) {stCurrentIndex = 1}) (dummyChunk 1 1 1 1)
  p1Norm <- normWs <$> TIO.readFile p1Path
  assertBool
    "Chunk 1 reader prompt omits chunk_0000.md and Cold-Start & Mid-Chapter Continuity section"
    ( not ("chunk_0000.md" `T.isInfixOf` p1Norm)
        && not ("### Cold-Start & Mid-Chapter Continuity" `T.isInfixOf` p1Norm)
    )

  pMidPath <-
    writeCurrentPromptFile
      tmp
      ((baseDummyState 12) {stCurrentIndex = 3, stStoryRecords = take 2 priorRecs})
      (dummyChunk 3 2 2 2)
  pMidNorm <- normWs <$> TIO.readFile pMidPath
  assertBool
    "Mid-chapter non-rotated reader prompt mandates chunk_0002.md and conditionally includes by_chronology.md for newly spawned instances"
    ( "mid-chapter split" `T.isInfixOf` pMidNorm
        && "chunks/chunk_0002.md" `T.isInfixOf` pMidNorm
        && "newly spawned conversation" `T.isInfixOf` pMidNorm
        && "predictions/by_chronology.md" `T.isInfixOf` pMidNorm
    )
  assertBool
    "Reader prompt highlights Bullet 1 updates and welcomes external canon"
    ("Core Premise, Timeline & Baseline Facts (Persistent)" `T.isInfixOf` promptNorm && "Connecting external canon" `T.isInfixOf` promptNorm)
  assertBool
    "Reader prompt has zero quarantine-leak ban phrasing"
    (not ("quarantine leak" `T.isInfixOf` T.toLower promptNorm))

  assertBool
    "Reader prompt interpolates literal [SUBAGENT_DONE | Chunk 0007 | lets-read-blind-reader] notice"
    ("[SUBAGENT_DONE | Chunk 0007 | lets-read-blind-reader]" `T.isInfixOf` promptNorm)

  fcPromptPath <- writeCurrentFactCheckPromptFile tmp stRot "Story sum" "Entry sum"
  fcPromptTxt <- TIO.readFile fcPromptPath
  let fcNorm = normWs fcPromptTxt
  assertBool
    "Fact-check prompt interpolates literal [SUBAGENT_DONE | Chunk 0007 | lets-read-fact-checker] notice"
    ("[SUBAGENT_DONE | Chunk 0007 | lets-read-fact-checker]" `T.isInfixOf` fcNorm)
  assertBool
    "Fact-check prompt forbids memory.md as proof & welcomes canon connections"
    ("Never treat `memory.md` as proof" `T.isInfixOf` fcNorm && "Connecting external canon" `T.isInfixOf` fcNorm)
  assertBool
    "Fact-check prompt has zero quarantine-leak policing"
    (not ("quarantine leak" `T.isInfixOf` T.toLower fcNorm))

  -- Commentary-critic prompt: Chunk 1 vs. non-rotated Chunk 4 vs. rotated Chunk 8 + prior critique filtering + symmetric tags
  crit1Path <-
    writeCurrentCriticPromptFile
      tmp
      ((baseDummyState 12) {stCurrentIndex = 1, stPendingLinterWarnings = ["- **[Deterministic Style Linter (`LetsRead`)]** Overlong summary."]})
  crit1Norm <- normWs <$> TIO.readFile crit1Path
  assertBool
    "Chunk 1 critic prompt omits Deterministic Style Linter Hits, prior entries, and Previous Chunk's Critique"
    ( not ("Deterministic Style Linter" `T.isInfixOf` crit1Norm)
        && not ("by_chronology.md" `T.isInfixOf` crit1Norm)
        && not ("Previous Chunk's Critique" `T.isInfixOf` crit1Norm)
        && "[What Worked | MINOR / MODERATE / STRONG]" `T.isInfixOf` crit1Norm
        && "[What Didn't Work | MINOR / MODERATE / STRONG]" `T.isInfixOf` crit1Norm
    )

  crit4Path <- writeCurrentCriticPromptFile tmp ((baseDummyState 12) {stCurrentIndex = 4})
  crit4Norm <- normWs <$> TIO.readFile crit4Path
  assertBool
    "Non-rotated Chunk 4 critic prompt includes entries/chunk_0001..0003.md and entries/by_chronology.md conditionally for newly spawned instances"
    ( "newly spawned conversation" `T.isInfixOf` crit4Norm
        && "entries/by_chronology.md" `T.isInfixOf` crit4Norm
        && "entries/chunk_0001.md" `T.isInfixOf` crit4Norm
        && "entries/chunk_0002.md" `T.isInfixOf` crit4Norm
        && "entries/chunk_0003.md" `T.isInfixOf` crit4Norm
    )

  let prevFbDoc =
        renderCriticFeedbackMarkdown
          tmp
          7
          False
          []
          []
          [ "- **[Deterministic Style Linter (`LetsRead`)]** Your previous `[Story]` summary ran past the 250-char budget across a wrapped continuation line."
          , "- **[Callback & Continuity Audit (`LetsRead`)]** Unverified prior chunk ref."
          , "- **[Persona & Lens]** Conversational harbor liveblogger."
          , "- **[What Worked | MINOR]** Brief funny quip on the foghorn."
          , "- **[What Didn't Work | STRONG]** Recounted the pier dialogue beat-by-beat instead of reacting to it."
          ]
  TIO.writeFile (tmp </> "critic_feedback.md") prevFbDoc
  crit8Path <-
    writeCurrentCriticPromptFile
      tmp
      ((baseDummyState 12) {stCurrentIndex = 8, stPendingLinterWarnings = ["- **[Deterministic Style Linter (`LetsRead`)]** Another lint."]})
  crit8Norm <- normWs <$> TIO.readFile crit8Path
  assertBool
    "Rotated Chunk 8 critic prompt mandates entries/chunk_0005..0007.md + entries/by_chronology.md and embeds prior editorial critique without linter/audit lines"
    ( "mandatory cold-start comparison baseline on this rotated turn" `T.isInfixOf` crit8Norm
        && "entries/by_chronology.md" `T.isInfixOf` crit8Norm
        && "entries/chunk_0005.md" `T.isInfixOf` crit8Norm
        && "entries/chunk_0006.md" `T.isInfixOf` crit8Norm
        && "entries/chunk_0007.md" `T.isInfixOf` crit8Norm
        && not ("entries/chunk_0004.md" `T.isInfixOf` crit8Norm)
        && "## Previous Chunk's Critique (Chunk 7)" `T.isInfixOf` crit8Norm
        && "[What Didn't Work | STRONG]" `T.isInfixOf` crit8Norm
        && not ("250-char budget" `T.isInfixOf` crit8Norm)
        && not ("Deterministic Style Linter" `T.isInfixOf` crit8Norm)
        && not ("Callback & Continuity Audit" `T.isInfixOf` crit8Norm)
    )

  p8ReaderPath <- writeCurrentPromptFile tmp ((baseDummyState 12) {stCurrentIndex = 8, stStoryRecords = priorRecs}) (dummyChunk 8 8 1 1)
  p8ReaderNorm <- normWs <$> TIO.readFile p8ReaderPath
  assertBool
    "Reader prompt with critic_feedback.md surfaces weight-calibrated STRONG / MODERATE / MINOR uptake guidance"
    ( "protect strengths marked `STRONG` in `What Worked`" `T.isInfixOf` p8ReaderNorm
        && "priority craft corrections" `T.isInfixOf` p8ReaderNorm
    )

  let (_, _, parsedWithHdr) =
        parseCriticAndFactSections
          "=== PERSONA & STYLE CRITIQUE ===\n- **[Persona & Lens]** Conversational.\n- **[What Worked | STRONG]** Sharp riff.\n- **[What Didn't Work | MINOR]** Watch repeating 'honestly'.\n"
      (_, _, parsedHeaderless) =
        parseCriticAndFactSections
          "- **[Persona & Lens]** Conversational.\n- **[What Worked | MINOR]** Brief quip.\n- **[What Didn't Work | STRONG]** Pure plot summary.\n"
  assertEq "parseCriticAndFactSections parses symmetric tags with section header" 3 (length parsedWithHdr)
  assertEq "parseCriticAndFactSections parses [What Worked] and [What Didn't Work] in headerless fallback mode" 3 (length parsedHeaderless)

  let auditSkippedPrev =
        SubagentToolAudit
          { staSource = "parent_log"
          , staUsedSearchWeb = Just False
          , staUsedVerificationTools = Just True
          , staReadFiles = ["current_chunk.md", "memory.md"]
          , staPriorTranscriptReadFiles = []
          , staIsFirstTurnInTranscript = Just True
          }
      (mPrev1, cbCnt1, warns1) = auditReaderToolUsage 7 True "Great chapter!" auditSkippedPrev
  assertEq "Rotated reader skipping chunk_0006.md -> Just False" (Just False) mPrev1
  assertEq "Callback reads count is 0" 0 cbCnt1
  assertEq "Emits 1 rotation continuity audit warning" 1 (length warns1)

  let auditReadPrev =
        auditSkippedPrev
          { staReadFiles =
              [ "current_chunk.md"
              , "memory.md"
              , "chunks/chunk_0006.md"
              , "chunks/by_chronology.md"
              , "entries/by_chronology.md"
              , "predictions/by_chronology.md"
              , "entries/chunk_0005.md"
              ]
          }
      (mPrev2, cbCnt2, warns2) = auditReaderToolUsage 7 True "Great chapter!" auditReadPrev
  assertEq "Rotated reader reading chunks/chunk_0006.md -> Just True" (Just True) mPrev2
  assertEq "by_chronology.md and entries/chunk_0005.md are not miscounted as leaf story chunk reads" 1 cbCnt2
  assertEq "Zero warnings when chunk_0006.md and cold-start indexes were read" 0 (length warns2)

  writeCurrentChunkFile (tmp </> "current_chunk.md") chk7 12 12
  let fcAuditNoPrior =
        SubagentToolAudit
          { staSource = "response_header"
          , staUsedSearchWeb = Just False
          , staUsedVerificationTools = Just True
          , staReadFiles = ["current_chunk.md", "entries/chunk_0007.md", "memory.md"]
          , staPriorTranscriptReadFiles = []
          , staIsFirstTurnInTranscript = Nothing
          }
      verifiedLinesBad =
        [ "- [OK | Source: chunks/chunk_0002.md] Verified earlier dock manifest."
        , "- [OK | Source: current_chunk.md] Confirmed callback from chunks/chunk_0003.md."
        , "- [OK | Source: current_chunk.md | Quote: \"This sentence is nowhere on the pier\"] Fabricated quote."
        ]
  (_, fcWarnsBad) <- auditFactCheckerClaims tmp 7 fcAuditNoPrior verifiedLinesBad []
  assertEq "Catches unread chunk_0002, misattributed chunk_0003, and bad quote" 3 (length fcWarnsBad)

  let fcAuditWithPrior =
        fcAuditNoPrior {staReadFiles = ["current_chunk.md", "entries/chunk_0007.md", "memory.md", "chunks/chunk_0002.md"]}
      verifiedLinesGood =
        [ "- [OK | Source: chunks/chunk_0002.md] Verified earlier dock manifest."
        , "- [OK | Source: current_chunk.md | Quote: \"Detective Lin stepped onto the foggy pier\"] Verified current scene."
        ]
  (_, fcWarnsGood) <- auditFactCheckerClaims tmp 7 fcAuditWithPrior verifiedLinesGood []
  assertEq "Zero fact-check audit warnings when prior chunk read and quote matches" 0 (length fcWarnsGood)

  let fcAuditPriorTurnOnly =
        fcAuditNoPrior {staPriorTranscriptReadFiles = ["chunks/chunk_0002.md"]}
  (_, fcWarnsStaleTurn) <-
    auditFactCheckerClaims
      tmp
      7
      fcAuditPriorTurnOnly
      ["- [OK | Source: chunks/chunk_0002.md] Relied on earlier turn read without re-reading on this turn."]
      []
  assertEq "Flags earlier-chunk citation when chunk_0002.md was only read on a prior turn" 1 (length fcWarnsStaleTurn)

  (_, rejCnt) <-
    verifyAndFilterCriticFactBullets
      tmp
      False
      ["- **[External Canon | Source: search_web(\"harbor lore\") | Work: Harbor Tales]** Uninvoked search."]
  assertEq "Rejects External Canon dispute when search_web was not invoked" 1 rejCnt

testRec10HiddenScriptAndResearchVerification :: IO ()
testRec10HiddenScriptAndResearchVerification = withTempDir "rec10-research" $ \tmp -> do
  let st1 = (baseDummyState 6) {stCurrentIndex = 1}
      chk1 = dummyChunk 1 1 1 1
  sp1Path <- writeCurrentScriptPromptFile tmp st1 chk1
  sp1Txt <- TIO.readFile sp1Path
  assertBool
    "Chunk 1 script prompt omits prior chunk_0000.md and by_chronology.md"
    (not ("chunk_0000.md" `T.isInfixOf` sp1Txt) && not ("by_chronology.md" `T.isInfixOf` sp1Txt))

  let st3 = (baseDummyState 6) {stCurrentIndex = 3}
      chk3 = dummyChunk 3 2 1 2
  sp3Path <- writeCurrentScriptPromptFile tmp st3 chk3
  sp3Txt <- TIO.readFile sp3Path
  assertBool
    "Chunk 3 script prompt includes chunks/chunk_0002.md, chunks/by_chronology.md, and entries/by_chronology.md"
    ( "chunk_0002.md" `T.isInfixOf` sp3Txt
        && "chunks/by_chronology.md" `T.isInfixOf` sp3Txt
        && "entries/by_chronology.md" `T.isInfixOf` sp3Txt
    )

  wspPath <- writeWrapupScriptPromptFile tmp ((baseDummyState 6) {stCurrentIndex = 6, stCurrentRecorded = True, stCurrentJudged = True})
  wspTxt <- TIO.readFile wspPath
  assertBool
    "Wrapup script prompt includes hall_of_fame.md and both by_chronology.md indexes"
    ( "hall_of_fame.md" `T.isInfixOf` wspTxt
        && "chunks/by_chronology.md" `T.isInfixOf` wspTxt
        && "entries/by_chronology.md" `T.isInfixOf` wspTxt
    )

  rpPath <- writeCurrentResearchPromptFile tmp st3 False "=== DRAFT COMMENTARY ===\nWait, didn't Mara drop the brass key at Pier 2?"
  rpTxt <- TIO.readFile rpPath
  assertBool
    "Research prompt embeds stripped draft and enforces quarantine silence"
    ("Mara drop the brass key" `T.isInfixOf` rpTxt && "completely blind to this draft" `T.isInfixOf` normWs rpTxt)
  assertBool
    "Research prompt states explicit story text takes precedence over external sources and canon and clarifies pre-story baseline canon"
    ( "takes precedence over external sources and canon" `T.isInfixOf` normWs rpTxt
        && "explicitly sets this story *after* an already-named external work" `T.isInfixOf` normWs rpTxt
    )

  createDirectoryIfMissing True (tmp </> "chunks")
  createDirectoryIfMissing True (tmp </> "entries")
  createDirectoryIfMissing True (tmp </> "predictions")
  createDirectoryIfMissing True (tmp </> "archive" </> "memory")
  TIO.writeFile
    (tmp </> "chunks" </> "chunk_0001.md")
    "\"Good evening, Inspector,\" Mara said at the pier. Later that night, the foghorn sounded twice. Inspector Lin found the silver whistle beside Pier 2."
  TIO.writeFile (tmp </> "chunks" </> "chunk_0004.md") "Future spoiler chunk that must never be accepted on Chunk 3."
  TIO.writeFile (tmp </> "entries" </> "chunk_0002.md") "I joked that the harbor seagulls are running the smuggling ring."
  TIO.writeFile (tmp </> "entries" </> "chunk_0003.md") "Same-chunk entry not yet valid before Chunk 3 is recorded."
  TIO.writeFile (tmp </> "predictions" </> "pred_0001.md") "**Clue/Anomaly**: Silver whistle on Pier 2 -> **Theory**: The bosun signaled the cutter."
  TIO.writeFile (tmp </> "predictions" </> "hall_of_fame.md") "Confirmed Hit: Chunk 0001 bosun whistle bet."
  TIO.writeFile (tmp </> "archive" </> "memory" </> "curated_0002.md") "Early theory noted: harbor clerk might be covering for the cutter."

  assertEq
    "parseResearchNotesSection returns empty list on - NONE"
    []
    (parseResearchNotesSection "<!-- TOOLS: read_file(current_chunk.md, memory.md) -->\n=== RESEARCH NOTES ===\n- NONE\n")

  let rawResearchMix =
        T.unlines
          [ "=== RESEARCH NOTES ==="
          , "- **[Earlier Story Passage | Source: chunks/chunk_0001.md | Quote: \"Inspector Lin found the silver whistle beside Pier 2.\"]** Chapter 1 established a silver whistle on Pier 2, not a brass key."
          , "- **[Prior Session Entry | Source: entries/chunk_0002.md | Quote: \"harbor seagulls are running the smuggling ring\"]** Running gag from Chunk 0002."
          , "- **[Prior Session Entry | Source: archive/memory/curated_0002.md | Quote: \"harbor clerk might be covering for the cutter\"]** Earlier reader notebook belief after Chunk 0002."
          , "- **[Prior Prediction | Source: predictions/pred_0001.md | Quote: \"Silver whistle on Pier 2\"]** Active Chunk 0001 bet."
          , "- **[External Canon / Reference | Source: search_web(\"maritime bosun whistle signal\") | Work: Naval Tradition]** Bosun pipes signal deck crews."
          , "- **[Earlier Story Passage | Source: chunks/chunk_0001.md | Quote: \"Fabricated quote nowhere in chunk 1\"]** Should be dropped."
          , "- **[Earlier Story Passage | Source: chunks/chunk_0004.md | Quote: \"Future spoiler chunk\"]** Out-of-bounds chunk > curIdx."
          , "- **[Prior Session Entry | Source: entries/chunk_0003.md | Quote: \"Same-chunk entry\"]** Out-of-bounds entry == curIdx on non-wrapup."
          , "- **[Earlier Story Passage | Source: chunks/chunk_0001.md | Quote: \"Inspector Lin found the silver whistle\"]** As script-writer noted in the draft commentary, this was Pier 2."
          ]
      parsedMix = parseResearchNotesSection rawResearchMix
      auditWithSearch =
        SubagentToolAudit
          { staSource = "response_header"
          , staUsedSearchWeb = Just True
          , staUsedVerificationTools = Just True
          , staReadFiles =
              [ "current_chunk.md"
              , "memory.md"
              , "chunks/chunk_0001.md"
              , "chunks/chunk_0004.md"
              , "entries/chunk_0002.md"
              , "entries/chunk_0003.md"
              , "archive/memory/curated_0002.md"
              , "predictions/pred_0001.md"
              , "predictions/hall_of_fame.md"
              ]
          , staPriorTranscriptReadFiles = []
          , staIsFirstTurnInTranscript = Nothing
          }
  (verifiedMix, rejMix) <- verifyAndFilterResearchBullets tmp 3 False auditWithSearch parsedMix
  assertEq "Keeps all 5 valid receipt-backed research bullets (chunk, entry, memory snapshot, pred, search_web)" 5 (length verifiedMix)
  assertEq "Rejects fabricated quote, future chunk, current-chunk entry, and quarantine meta-leak" 4 rejMix

  (verifiedWrapHof, rejWrapHof) <-
    verifyAndFilterResearchBullets
      tmp
      3
      True
      auditWithSearch
      ["- **[Prior Prediction | Source: predictions/hall_of_fame.md | Quote: \"Confirmed Hit: Chunk 0001 bosun whistle bet.\"]** Scoreboard entry on Wrapup."]
  assertEq "Allows predictions/hall_of_fame.md citation on Wrapup round" (1, 0) (length verifiedWrapHof, rejWrapHof)

  let bridgeAndDialogueBullets =
        parseResearchNotesSection $
          T.unlines
            [ "=== RESEARCH NOTES ==="
            , "- **[Earlier Story Passage | Source: chunks/chunk_0001.md | Quote: \"Later that night [...] beside Pier 2.\"]** Single-quote [...] bridge."
            , "- **[Earlier Story Passage | Source: chunks/chunk_0001.md | Quote: \"Later that night, the foghorn sounded twice.\" [...] \"Inspector Lin found the silver whistle beside Pier 2.\"]** Split-quote [...] bridge."
            , "- **[Earlier Story Passage | Source: chunks/chunk_0001.md | Quote: \"\"Good evening, Inspector,\" Mara said at the pier.\"]** Nested dialogue quotes."
            , "- **[Earlier Story Passage | Source: chunks/chunk_0001.md | Quote: \"Inspector Lin found the silver whistle [...] Later that night, the foghorn sounded twice.\"]** Out-of-order [...] bridge must be rejected."
            ]
  (verifiedBridges, rejBridges) <- verifyAndFilterResearchBullets tmp 3 False auditWithSearch bridgeAndDialogueBullets
  assertEq
    "Verifies in-order [...] bridges (inside or between quotes) and nested dialogue quotes while rejecting out-of-order [...] bridges"
    (3, 1)
    (length verifiedBridges, rejBridges)

  let auditNoSearchNoRead =
        auditWithSearch
          { staUsedSearchWeb = Just False
          , staReadFiles = ["current_chunk.md", "memory.md"]
          }
  (verifiedNone, rejAll) <- verifyAndFilterResearchBullets tmp 3 False auditNoSearchNoRead (take 5 parsedMix)
  assertEq "Drops unread file citations and uninvoked search_web bullets" 0 (length verifiedNone)
  assertEq "All 5 un-receipted bullets counted as rejected" 5 rejAll

  let renderedPacket = renderCurrentResearchMarkdown tmp 3 False verifiedMix
      extractedRefs = extractVerifiedResearchChunkRefs renderedPacket
  assertEq "extractVerifiedResearchChunkRefs extracts [1] from rendered current_research.md" [1] extractedRefs
  assertBool
    "Rendered current_research.md explains the 3-level Story-Factual Hierarchy clearly"
    ( "## Story-Factual Hierarchy" `T.isInfixOf` renderedPacket
        && "### 1. Explicit Story Text" `T.isInfixOf` renderedPacket
        && "### 2. External Canon and Reference Material" `T.isInfixOf` renderedPacket
        && "### 3. Prior Predictions, Session Entries, and Memory Snapshots" `T.isInfixOf` renderedPacket
    )

  let readerAuditUsingPacket =
        SubagentToolAudit
          { staSource = "response_header"
          , staUsedSearchWeb = Just False
          , staUsedVerificationTools = Just True
          , staReadFiles = ["current_chunk.md", "memory.md", "current_research.md", "chunks/chunk_0006.md"]
          , staPriorTranscriptReadFiles = []
          , staIsFirstTurnInTranscript = Just True
          }
      (mPrevRot, _, warnsCredited) =
        auditReaderToolUsageWithResearch
          7
          True
          [1]
          "Calling back to the whistle in `chunks/chunk_0001.md`!"
          readerAuditUsingPacket
  assertEq "Rotated reader reading chunk_0006.md + current_research.md satisfies rotation check" (Just True) mPrevRot
  assertEq "Citation of chunks/chunk_0001.md covered by current_research.md emits 0 warnings" 0 (length warnsCredited)

  let readerAuditSkippedMemory =
        readerAuditUsingPacket
          { staReadFiles = ["current_chunk.md", "current_research.md"]
          , staIsFirstTurnInTranscript = Just False
          }
      (_, _, warnsSkippedMem) =
        auditReaderToolUsageWithResearch 6 False [] "Warm turn skipping memory.md." readerAuditSkippedMemory
      readerAuditChunkAlias =
        readerAuditUsingPacket
          { staReadFiles = ["chunks/chunk_0006.md", "memory.md", "current_research.md"]
          , staIsFirstTurnInTranscript = Just False
          }
      (_, _, warnsChunkAlias) =
        auditReaderToolUsageWithResearch 6 False [] "Warm turn reading chunks/chunk_0006.md instead of current_chunk.md." readerAuditChunkAlias
  assertBool
    "Reader skipping memory.md emits 1 mandatory-read warning mentioning `memory.md`"
    (length warnsSkippedMem == 1 && any ("`memory.md`" `T.isInfixOf`) warnsSkippedMem)
  assertEq "Reader reading chunks/chunk_0006.md + memory.md satisfies mandatory current-chunk check" 0 (length warnsChunkAlias)

  let readerAuditStaleResearch =
        readerAuditUsingPacket
          { staReadFiles = ["current_chunk.md", "memory.md"]
          , staPriorTranscriptReadFiles = ["current_research.md"]
          , staIsFirstTurnInTranscript = Just False
          }
      (_, _, warnsStaleResearch) =
        auditReaderToolUsageWithResearch
          6
          False
          [1]
          "Calling back to the whistle in `chunks/chunk_0001.md`!"
          readerAuditStaleResearch
  assertBool
    "current_research.md in staPriorTranscriptReadFiles only does not credit researchChunkRefs on a later turn"
    (length warnsStaleResearch == 1 && any ("`chunks/chunk_0001.md`" `T.isInfixOf`) warnsStaleResearch)
