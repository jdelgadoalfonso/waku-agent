---
name: self-knowledge
description: Self-knowledge — skills, graphs, grafos, herramientas, memoria, dispones, capacidades, compiled plugins, asistente.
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
