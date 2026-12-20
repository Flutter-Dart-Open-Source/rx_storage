# Stream timeline image prompt

Generated with the built-in imagegen tool. Final asset: `stream-timeline.png`.

```text
Use case: infographic-diagram.
Create one polished wide landscape README diagram for the Dart package rx_storage. The diagram explains the notification and read timeline for a single observer. Use an opaque white background, dark navy text, teal for the observed key and rereads, and muted gray for an unrelated key. Keep the layout flat, crisp, uncluttered, and very readable at 720 pixels wide. Use clear large text and roomy margins. No decorative objects.

Title, verbatim: "Observing a single key"
Code-style subtitle, verbatim: "observe(K1, decoder)"

The main diagram has exactly four evenly spaced time columns, left to right, and a separate left label column. Make the top and bottom row straight horizontal timelines. The upper row label is "Trigger". Its four pills, in exactly this order, are "Listen", "Write K1", "Write K2", "Clear". The lower row label is "Observer". Put a teal pill reading "Read K1" below Listen, below Write K1, and below Clear. Leave the lower row completely empty beneath Write K2. Draw only three short teal downward arrows, connecting Listen, Write K1, and Clear to their own Read K1 pills. Write K2 is gray and has no downward arrow. There are exactly four upper pills, three lower pills, and three downward arrows. First column illustrates the initial read. The last column is a global clear and still causes a read of K1.

Below the diagram centered on one line, place exactly this text as the shared step sequence: "Read storage → Decode → Emit"
That line applies to every read shown. Use left-to-right time arrows for the two lanes if space permits. Do not add any other words, letters, icons, events, badges, legend, or watermark. Use spelling exactly as specified. The image documents cause and read scope, with no numeric values or fixed timing claims.
```
