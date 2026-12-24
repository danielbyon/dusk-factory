# dusk-factory
My interpretation of the Dark Factory LLM software factory pattern

## Architecture

Dusk Factory will coordinate development tasks from a Mac service and supervise native execution on macOS and Windows. The architecture review is complete. Q19 will test three assumptions in parallel before the execution architecture is finalized.

1. **Mac Desktop.** Can the Owner observe, steer and interrupt a live session created by the service?
2. **Native Windows.** Can the Mac recover reliable evidence of accepted work and execution after a connection loss?
3. **Durable service.** Can the Swift service honor Owner restrictions, recover from crashes and keep independent work moving?

The [architecture decision record](docs/adr/0001-deterministic-orchestration.md) defines the approved behavior, accepted risks and qualification plan. The [gap assessment](docs/architecture-gap-assessment.md) explains what remains to be demonstrated. The [glossary](GLOSSARY.md) defines the project’s terms.
