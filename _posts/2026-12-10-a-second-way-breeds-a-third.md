---
layout: post
title: "A Second Way Breeds a Third"
date: 2026-12-10
description: "Agents copy the code they read, so one job done two ways soon becomes three; a plain regex test that the agent writes itself keeps the old way from coming back."
tags: [coding-agents, testing, drift]
---

A year ago, a popular idea was that with agents, [technical debt had entered a zero-interest-rate era](https://worksonmymachine.ai/p/entering-technical-debts-zirp-era): cleaning up code now costs almost nothing, so there is no need to fear debt. Around the same time, token-maxxing came into fashion. Both ideas pushed people to try more and to take on work they would not have touched before.

In recent months I feel the conversation has changed: everyone is talking about code quality again. Models did get smarter, as promised, but that alone is not enough to get rid of debt. Refactoring really did get cheaper, but it does not happen on its own. It needs the attention of someone who cares. And debt has never stood still: it grew with every commit, and with agents it grows faster. There are several reasons code gets worse with agents:

- agents eagerly chase edge cases nobody asked for;
- when the task and the plan are not worked out well enough, the agent builds a lot that nobody needs;
- agents love comments, though whether comments are needed is still up for debate;
- agents do the same job in several different ways — drift.

This post is about drift and one way to fight it.

## Drift

Drift is when one job in a project is done in two or more ways. Say one place counts the days since the last card review by the learner's calendar, in their time zone, while another simply divides the time difference by 86,400 seconds. The answer is almost always the same. But near midnight and on the day the clocks change, the second way is off by a day, and the learner sees a card on the wrong day.

Another common case is a wrapper. The project calls an external API through its own client, but in new code the agent called the HTTP library directly. Now one place calls the API through the wrapper and another goes around it. Drift like this is easy to catch by keywords: the library's name in application code outside the wrapper is a signal by itself.

The zero-interest idea treats debt as a passive weight: it sits in the code, gets in the way of changes, and waits to be cleaned up. But to an agent, existing code is the template for new code. As long as the project has one way, the agent simply repeats it. Once a second way appears, neither looks like the main one, so in the next session the agent picks whichever it sees first or invents a third. The faster the work moves, the more sessions learn from a bad example, and the interest on this kind of debt only grows.

The same goes for sensible exceptions. Somewhere in an admin report, dividing by 86,400 is fine: the report needs a rough number, and being off by a day bothers no one. A person will see that it is an exception. An agent that comes across this code takes it as a template and repeats it where that number decides when to show a card. And then it explains that the code already did it that way.

The reverse is also true. When every job in a project is done in one standard way, an agent writes good code even on a weak model: it has something to copy.

## Rules are not enough

A custom RuboCop cop or an [archspec](https://github.com/crmne/archspec) rule is a harpoon: it hits exactly what you aim it at. But a cop sees the syntax tree of one language, archspec sees which part of the app depends on which, and each rule takes real work to write. A project is full of smaller fish: external APIs go through the project's own client, `LearnerCalendar` counts the learner's days. Conventions like these come up all the time, and nobody writes a cop for each.

You can write them down in `AGENTS.md`, and I do. But the rule is written in one place, and the code has dozens of examples. When they disagree, the agent usually follows the example. Besides, people and agents alike soon stop reading a long list of "do X through Y" rules.

## Guards

My `AGENTS.md` has a rule about drift. When a task touches a place where the same job is done in different ways, the agent converges all of them on one way in the same commits. And it writes a guard: a small test that scans the source for the old way and goes red if it comes back.

Here is the guard for those 86,400-second days:

```ruby
class LearnerDayTest < ConventionTest
  guard "the scheduler counts learner days, not 86,400-second days",
    scope: [ "app/models/card.rb", "app/models/cards/**/*.rb", "lib/scheduler_vectors{,/**/*}.rb" ],
    canonical: [ "app/models/cards/fsrs.rb", /calendar\.start_of\(/ ],
    forbidden: %r{/\s*1\.day\b|\*\s*1\.day\.to_i|86_?400\b},
    example: "((Time.current - last_review_at) / 1.day).to_i",
    use: "calendar.days_between(from, to) and calendar.start_of(day) (LearnerCalendar)"
end
```

If an agent divides by a 24-hour day somewhere in the card code again:

```ruby
((Time.current - last_review_at) / 1.day).floor
```

the test shows where, and what to use instead:

```
the scheduler counts learner days, not 86,400-second days. Use calendar.days_between(from, to) and calendar.start_of(day) (LearnerCalendar) instead of:
  app/models/cards/streak.rb:4
```

It is a "do it this way" hint, and the agent gets it on the first test run after doing things its own way. It fixes the code itself, in the same session, and mistakes like this usually do not reach review.

The guard leaves the admin report alone: it looks only at the card code, where the schedule depends on the day. If an exception is needed inside those files, it goes into `allow`. It stays in its own file, and a copy anywhere else makes the test go red.

Technically a guard is grep inside a test. If a cop is a harpoon, this is a trawl net: crude and cheap, and it takes anything that is text. One guard often covers Ruby, ERB templates, and JavaScript at once.

What matters most is that the agent writes the guard itself, right after it converges on one way. Without a guard the old way comes back: from leftovers in the code, from the model's memory, or from a parallel session that never saw the change. Then the same place has to be cleaned up again. A guard gives the drift rule in `AGENTS.md` backing in the code, and that backing grows with the project.

## Limits

None of this is 100% reliable. A guard does not look for drift; it only keeps the old way out of places that have already been cleaned up. The agent has to notice new drift itself while it works in the code; if it does not, the drift stays. So from time to time I run the `/drift` skill: the model looks for places where the same job is done in different ways, and I decide which of them to converge and which way to keep.

A net has holes. A regex checks text, not meaning, so the day guard catches division by `1.day` and the number 86,400 but misses `/ 24.hours`, which is the same mistake. I do not fix that: a guard is meant for an accidental copy from a nearby file, and review will catch a deliberate bypass.

An agent can get the guard itself wrong, so the base class checks the guards too. The test fails if the files in `scope` or the pattern in `canonical` are gone (the feature was removed, and it is time to delete the guard), if an `allow` entry no longer excludes anything, or if the regex does not match even its own `example`.

Rules that need the structure of the code cannot be expressed as a regex. Those are fish for the harpoon: a custom rule in RuboCop or ESLint.

## The code

I published the approach in a repository, [drift-esp](https://github.com/kryzhovnik/drift-esp). It holds the rule for `AGENTS.md` or `CLAUDE.md`, the `/drift` skill for Claude Code, and a Minitest base class of about a hundred lines. The class is easier to copy into a project than to add as a gem. For RSpec, Vitest, or pytest, an agent will rewrite it itself, and the set of checks in the repository will show that the port behaves the same.
