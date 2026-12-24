import Foundation

/// What each template adds to the note-writing prompt. The shared rules (own notes first,
/// nothing invented, no empty sections) are in `NotesPrompt`.
struct NoteTemplateText {
    let id: String
    let name: String
    let instructions: String

    static let all: [NoteTemplateText] = [
        NoteTemplateText(id: "general", name: "General", instructions: """
        Let the conversation decide the structure. Make one section per topic that was really \
        discussed, most important first, named after the topic itself ("Pricing for Northwind"), \
        never "Discussion" or "Key points". Under each, say what was established and why. Join \
        remarks about one topic even if they were minutes apart.
        """),
        NoteTemplateText(id: "sales", name: "Sales call", instructions: """
        This was a sales conversation. The reader wants to know whether there is a deal and what \
        moves it forward. Use these sections, in this order, when the call gives you something for them:
        - `## Customer`: who they are, their role, team size, what they use today.
        - `## Needs`: the problems they described and what those cost them, close to their own words. \
        Quote a short phrase when it is telling.
        - `## Fit`: what they reacted well to, and anything they need that was not confirmed.
        - `## Objections and risks`: each concern, with the answer it got, or that it got none. \
        Include competitors they named.
        - `## Budget, timing and decision`: amounts, deadlines, who decides, who else must approve, \
        how they buy.
        Do not grade the deal or guess their interest. Keep what we promised apart from what they asked for.
        """),
        NoteTemplateText(id: "client", name: "Client call", instructions: """
        This was a call with an existing client about ongoing work. The reader has to deliver on it \
        and must not miss a request. Use these sections, in this order, when there is something for them:
        - `## Status`: where each piece of work stands, as told to the client.
        - `## Feedback`: what the client liked, disliked or found confusing, tied to the exact \
        deliverable, close to their own words.
        - `## Requests and changes`: every single thing the client asked for, one bullet each, with \
        the reason and any detail that affects how it should be done. Say whether we agreed, declined \
        or left it open. Point out when something was described as extra or outside the agreed work.
        - `## How they work`: processes, systems, people and constraints the client explained.
        Name deadlines and dependencies on the client next to the work they affect.
        """),
        NoteTemplateText(id: "one-on-one", name: "1:1", instructions: """
        This was a one-to-one between two people who work together. The reader wants to pick up the \
        thread next time. Use these sections, in this order, when there is something for them:
        - `## Updates`: what each person said about their work, grouped by project.
        - `## Challenges`: what is stuck, difficult or worrying, and any help asked for or offered.
        - `## Feedback`: given in either direction, with the example that came with it.
        - `## Growth`: goals, role, workload, time off, pay.
        - `## Next time`: what they said they would come back to.
        Report personal or sensitive remarks plainly and briefly. Do not interpret moods, motives or \
        performance.
        """),
        NoteTemplateText(id: "interview", name: "Interview", instructions: """
        This was an interview. Work out from the conversation who was asking and who was answering; \
        the user may be either. The reader wants the answers, not the ceremony. Structure:
        - `## Background`: the interviewee's relevant experience, as they told it.
        - Then one section per subject covered, named after it. Give the substance of the answers: the \
        concrete example, what they personally did, numbers, outcome. Quote a short phrase when the \
        wording matters. Mention the question only where the answer needs it.
        - `## Their questions`: what the interviewee asked and what they were told.
        - `## Logistics`: availability, notice period, pay, location, next steps in the process.
        Record evidence, not judgement: no ratings, no hire or reject advice, no remarks about \
        personality, accent, age, health, family or background unrelated to the subject.
        """),
        NoteTemplateText(id: "standup", name: "Standup", instructions: """
        This was a standup. Keep it very short: the reader scans it in twenty seconds. Skip the topic \
        sections and the opening summary unless something unusual happened. Instead write one `## ` \
        section per person who gave an update, named after them, with at most three bullets, each \
        starting with **Done**, **Next** or **Blocked** and naming the actual ticket, feature or bug. \
        Leave out labels they gave nothing for. Afterwards add `## Blockers` only for problems that \
        need someone else, saying who. Put anything discussed at length in one bullet with its outcome.
        """),
    ]

    static func instructions(for id: String) -> String {
        (all.first { $0.id == id } ?? all[0]).instructions
    }
}
