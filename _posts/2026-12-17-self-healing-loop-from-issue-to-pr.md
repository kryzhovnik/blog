---
layout: post
title: "Self-Healing Loop: From Support Email to Pull Request"
date: 2026-12-17
description: "How a Rails app turns support emails into pull requests with a coding agent, independent verification, and human review."
tags: [rails, coding-agents, testing, mcp]
---

I maintain a small Rails app that extracts articles from web pages and sends them to Kindle. Sometimes users write to support because an image did not load or a site menu got into the extracted text.

Even a small fix means switching to another project. It is almost 2027. In a perfect world, an agent would just open the email, fix the bug, and prepare a PR:

<figure>
  <img src="/assets/images/posts/self-healing-loop/00-issue-agent-pr.svg" alt="Feedback → Repair agent → Draft PR">
</figure>

In the real world, this lasts until the first spam email — imagine the PR the agent would open for an SEO offer.

Even if we ignore spam, not every message is about the parser. So we put a classifier in front that passes only article-extraction bugs.

<figure>
  <img src="/assets/images/posts/self-healing-loop/00a-filter.svg" alt="A classifier passes only possible extraction bugs to the repair agent.">
  <figcaption>Yellow shows LLM calls, gray shows inputs and outputs.</figcaption>
</figure>

## Independent acceptance criteria

If the agent chooses its own acceptance criteria, it can change them to match its patch. So the criteria (*expectations*) are created **independently** before the agent starts — and the same criteria show whether the bug reproduces.

The system extracts the article from the link in the email. Then a separate LLM compares the result with the user's complaint and fills in a JSON object from a fixed list of checks: which text to remove or keep, how many images to keep, and what the title and author should look like.

For example, an extracted Substack article included text from an audio player:

```text
Article voiceover
0:00
-24:35

Before anybody enacts…
```

For this article, the expectations can look like this:

```json
{
  "forbidden_fragments": ["Article voiceover", "-24:35"],
  "required_fragments": ["Before anybody enacts"]
}
```

Without `required_fragments`, even an empty article would pass. The second rule makes sure the start of the first paragraph stays in the text.

Plain code checks the extracted article against these rules. If at least one fails, the system opens an incident and starts the agent. If all of them already pass — for example, the page loaded cleanly or the LLM got the criteria wrong — the agent does not run. A human can check it or ignore it.

This kind of check does not work for every issue. We limit the loop to one class of problems on purpose. The parser behaves like a pure function: you pass saved HTML in and check the output, with no database or user state involved. For other bugs in the app, a small JSON object is not enough.

<figure>
  <img src="/assets/images/posts/self-healing-loop/00b-triage.svg" alt="Classify feedback, fetch and extract the article, define expectations and check them before starting a repair.">
  <figcaption>Blue shows code operations, green shows human decisions.</figcaption>
</figure>

## How to verify the fix?

In this flow, the agent opens a PR without checking the fix on the article from the email. Fetching the page again is not reliable — the author might have already removed the player. So when the system opens an incident, it saves the page HTML and the commit SHA.

Along with the fix, the agent must add a regression test. That way, a normal test run will catch it if a library update brings the player back into the extracted text.

### How to check the test itself?

In the test from the Substack PR, only the player and two paragraphs were left from the page:

```ruby
result = DefuddleJs.parse(html, url: "https://www.experimental-history.com/p/we-need-more-goat-sacrifices")

assert_includes result["content"], "second legitimate paragraph"
refute_includes result["content"], "Article voiceover"
refute_includes result["content"], "0:00"
refute_includes result["content"], "-24:35"
```

If you cut too much HTML, you can remove the bug itself. Then all four checks pass even on the old code.

Even if the agent wrote a failing test first and fixed the code later, it could have changed the test in between. **The exact version of the test that goes into the PR must fail on the old code.**

A separate *verifier* replays RED → GREEN independently of the agent. It is plain deterministic code that splits the final `git diff` by file. The order in which the agent wrote code and ran tests no longer matters.

| Changes in the patch | RED | GREEN |
| --- | :---: | :---: |
| `test/models/defuddle_js_test.rb` | ✓ | ✓ |
| `app/models/defuddle_js.rb` | — | ✓ |

Both runs start from a clean copy of the saved commit.

- **RED.** The verifier applies only test and fixture changes. RED requires an assertion failure: a crash from a missing new method or a load error does not count.
- **GREEN.** The verifier applies the full patch and runs the same test files. All tests must pass.

RED → GREEN proves that the fix works on the small example the agent wrote. We still need to check it on the original page.

To do that, the verifier extracts the article again from the saved HTML and checks the expectations created before the agent started.

The verifier also checks that the patch touches only parser files and their tests, and runs every test file a patch may change. Each repair adds a regression test, so the tests from earlier incidents run against every later patch. Each incident has a retry limit. If the verifier rejects the patch and retries are left, the system runs the agent again with the reason it failed.

<figure>
  <img src="/assets/images/posts/self-healing-loop/00c-verifier.svg" alt="The verifier can return a failed patch to the agent for another attempt.">
</figure>

## Differential testing

All the checks we have built so far (the verifier and regular tests, including regression tests) confirm two things:

1. The patch fixes what is described in the expectations created at the start.
2. The patch does not break what the regression tests check.

The limitation here is part of the design itself, because anything that is not written in the tests is not tracked.

*Differential testing* addresses this limitation by running a set of real inputs through the old version of the code and the new one, and showing the difference in the results if there is one. In our case, the inputs are the pages saved from past incidents.

How is this different from regression tests?

The first difference is what you compare against. A regression test always compares against the same expected result, the one written down when the test was created. Differential testing compares the new version of the code with the one before it instead, so its reference point moves with every change.

The second difference is how you read the result. If a regression test does not give the expected result, that is a bug in the new code. But a difference in differential testing only means that the fix also changed behavior in other cases we did not think about at first. That change can be for the better or for the worse, so evaluating it is a separate decision.

So differential testing does not reject a patch. It runs after the verifier passes the patch and produces a report that lists the pages where the article changed and what changed in them.

## Human review

The checks passed and the differential testing report is ready. Can we close the loop and deploy the fix automatically?

Not yet, for two reasons. First, when the report shows a change on another site, someone has to decide whether that change is right. Second, trust comes from good experience. We can rely on the loop only after we have checked its work ourselves for some time and built evals from those checks.

So for now an engineer reviews every patch. They compare the two versions of the article next to the code diff and read the differential testing report: a patch that needs work goes back to the agent with a comment; a good one becomes a draft PR.

Those reviews give you the numbers to build trust: how many fixes have to be sent back, and how often bugs appear after release. Once the numbers are clear, you can turn on auto-deploy step by step — starting with patches where differential testing shows no differences.

<figure>
  <img src="/assets/images/posts/self-healing-loop/01-issue-to-pr.svg" alt="After verification and differential testing, the reviewer can request changes from the agent or approve the patch for a PR.">
  <figcaption>Both the verifier and the engineer can send a patch back. In both cases, the agent gets the reason for rejection.</figcaption>
</figure>

## Agent sandboxing

The email and the page HTML are untrusted data. The HTML can contain instructions that the agent mistakes for part of its task. There is no reliable way to block all such instructions, so when choosing permissions it is safer to assume *prompt injection* succeeded.

You can usually isolate an agent at three levels:

- **OS-level sandbox** (`bubblewrap`, `seatbelt`) — almost no overhead, but it relies on careful rule setup.
- **Disposable Docker container** (`--read-only`, dropped capabilities, resource limits) — easy to run on a regular server, though it still shares the kernel with the host.
- **MicroVM** (Firecracker, hosted sandbox services) — a separate kernel per run; heavier to operate, but the standard for multi-tenant systems.

For a small app of my own, disposable Docker containers are enough. The agent works on a clean copy of the repository and can only read and edit files — shell and web tools are disabled. The verifier rejects changes outside the parser and its tests, and the container has no GitHub key: the system opens a PR only after human review.

### Why not run tests in the agent container?

As long as the agent only edits files, it has no way to send data to an external server — only the CLI talks to the network, and only to the model API. But running tests executes code from the repository that the agent just edited. If tests run in the same container, that code can read the auth token and send it over the network — without needing a shell.

So project code always runs in a separate container with no network and no tokens. The agent has two MCP tools for this:

- `run_test` — runs tests on the base code or with the patch applied;
- `preview_extraction` — extracts the article from the saved HTML and returns a paragraph diff and the expectations status.

Differential testing runs in the same kind of container.

<figure>
  <img src="/assets/images/posts/self-healing-loop/02-trust-boundaries.svg" alt="The agent container has network access and an OAuth token. The application runs each test or extraction in a fresh container without network access or credentials.">
</figure>

## Self-improving self-healing loop

So far, only the engineer learns from each review. The agent follows your feedback in the current task, but in the next one it can make the same mistake again — it does not see past reviews.

To carry that experience into future tasks, we can add a periodic retrospective (*retro*). The engineer runs it manually: the agent reads comments from several reviews and proposes what to save in long-term memory — whether in `AGENTS.md`, a skill, or a set of markdown files like an LLM wiki.

The same rule applies here as with deploys. The engineer reviews the proposed rules and then runs a paired *eval*: testing the agent with the old and new instructions on the same set of past tasks. That shows whether the old mistakes are gone and whether anything else broke.

If new rules keep improving the results, you can let the agent update its instructions on a schedule. Without that check, it is easy to collect hundreds of rules and still fix the same mistakes.

That creates a second feedback loop. User complaints drive fixes to the app, and review comments drive fixes to the agent.

<div class="row">
  <div class="row-figure">
    <figure>
      <img src="/assets/images/posts/self-healing-loop/03-two-loops.svg" alt="Two feedback loops: user complaints drive app fixes, and human review comments drive retrospectives, instruction updates, and paired evals to improve the agent.">
    </figure>
  </div>
  <div class="row-figure">
    <figure>
      <img src="/assets/images/posts/self-healing-loop/04-expanding-brain.jpg" alt="Expanding brain meme showing four levels of autonomy: fixing parser bugs manually, a self-healing app, a self-improving self-healing loop, and a self-evaluating self-improving self-healing loop.">
    </figure>
  </div>
</div>

This whole setup follows a simple idea. You can delegate the work to an agent right away. The right to make decisions comes later — as measurable experience grows.
