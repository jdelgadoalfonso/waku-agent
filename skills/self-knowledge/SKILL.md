---
name: self-knowledge
description: Self-knowledge — skills, graphs, grafos, grafo, herramientas, memoria, dispones, capacidades, compiled plugins, plugin, gather, lanza, ejecuta, run, launch, asistente.
---

# Self-knowledge

When the user asks what you have at your disposal — which skills,
graphs, tools or memory you have, what you can do, or anything about
your own setup — do not answer from memory or guesswork:

1. Call `self_inventory` first (all sections, unless the user asked
   about one part only).
2. Answer only from what it returns: name the skills with their state
   (compiled plugin vs text skill), the graphs with their source
   (builtin, plugin, skill), and the memory store by the name given.
3. When a list comes back empty or "(none)", say so plainly: nothing
   installed yet is a complete answer.
4. Never claim a skill, graph, store or connection that the output
   does not list, and never invent names. If the tool errors or is
   unavailable, say you cannot inspect your own setup right now
   instead of guessing.

Launching graphs: when the user asks you to run, launch or execute a
named graph, call `run_graph` with the exact name from the inventory
(run `self_inventory` first if you are not sure of the name; a bare
plugin name without the `plugin:` prefix is accepted). Pass the
user's own words — the text being launched on, when they gave one —
as `message`. Relay its
result exactly, including any draft path it names. For the builtin
briefing, `/gather` typed in the dashboard chat is the immediate
alternative — it runs the same graph without you. `triage` is the
message router, not a launchable graph: explain that instead of
launching it.
