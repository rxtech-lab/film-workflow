import Foundation

/// Ready-made MotionSwift artwork. These are ordinary compositions: the operator
/// can open them in the editor and change the words, colors and timing.
nonisolated enum BroadcastTemplates {
    /// A JavaScript string literal, never markup.
    static func literal(_ text: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return String(decoding: try encoder.encode(text), as: UTF8.self)
    }

    private static func file(width: Int, height: Int, frames: Int, props: String = "", _ body: String) -> String {
        """
        import React from 'react';
        import { AbsoluteFill, useCurrentFrame, interpolate } from 'remotion';
        export const COMPOSITION_FPS = \(BroadcastFrame.fps);
        export const COMPOSITION_DURATION_IN_FRAMES = \(frames);
        export const COMPOSITION_WIDTH = \(width);
        export const COMPOSITION_HEIGHT = \(height);
        const clamp = { extrapolateLeft: 'clamp', extrapolateRight: 'clamp' } as const;
        export const MyComposition = (\(props)) => {
          const frame = useCurrentFrame();
        \(body)
        };
        """
    }

    private static let live = "{ live = { title: '', url: '', open: true, total: 0, options: [], fields: [] } }: any"

    static func title(_ title: String, animated: Bool) throws -> String {
        let font = min(84, max(10, 820 / max(1, title.count)))
        let motion = animated ? """
          const x = interpolate(frame, [0, 14, 21], [-960, 22, 10], clamp);
          const reveal = interpolate(frame, [9, 23], [0, 1], clamp);
        """ : """
          const x = 10;
          const reveal = 1;
        """
        return file(width: 960, height: 240, frames: BroadcastFrame.fps * 3, """
        \(motion)
          return <AbsoluteFill>
            <div style={{position:'absolute', left:x, top:20, width:940, height:200, borderRadius:28,
                         backgroundColor:'rgba(9,15,33,0.93)'}}>
              <div style={{position:'absolute', left:38, top:49, width:10, height:102, backgroundColor:'#3de0d4'}} />
              <div style={{position:'absolute', left:84, top:0, lineHeight:'200px', fontSize:\(font), whiteSpace:'nowrap',
                           fontWeight:700, color:'white', fontFamily:'Helvetica Neue', opacity:reveal}}>{\(try literal(title))}</div>
            </div>
          </AbsoluteFill>;
        """)
    }

    /// Bars for a vote, a score for a rating. Every number follows the poll.
    static func results(_ app: LiveApp) throws -> String {
        let field = app.fields.first { $0.kind == .choice } ?? app.fields.first { $0.kind == .rating } ?? app.fields.first
        let label = field?.label ?? app.title
        let votes = try literal(" " + (field == nil ? String(localized: "entries") : String(localized: "votes")))
        let id = try literal(field?.id ?? "")
        let head = 48 + 34 * min(3, max(1, (label.count + 27) / 28))
        let rows = field?.kind == .choice ? max(1, field?.options.count ?? 1) : 2
        let pitch = min(66, (640 - head - 54) / rows)
        let height = head + rows * pitch + 54
        let content = field?.kind == .choice ? """
              {rows.map((row: any, index: number) => {
                const enter = interpolate(frame, [6 + index * 3, 18 + index * 3], [0, 1], clamp);
                return <div key={row.id} style={{position:'absolute', left:28, top:\(head) + index * \(pitch), width:404, height:\(pitch), opacity:enter}}>
                  <div style={{position:'absolute', left:0, top:0, width:310, height:28, overflow:'hidden', whiteSpace:'nowrap', fontSize:21, lineHeight:'28px', fontWeight:600, color:'white'}}>{row.label}</div>
                  <div style={{position:'absolute', left:314, top:0, width:90, textAlign:'right', fontSize:21, lineHeight:'28px', fontWeight:700, color:row.share === best && best > 0 ? '#3de0d4' : 'white'}}>{Math.round(row.share * 100) + '%'}</div>
                  <div style={{position:'absolute', left:0, top:32, width:404, height:12, borderRadius:6, backgroundColor:'rgba(255,255,255,0.14)'}} />
                  <div style={{position:'absolute', left:0, top:32, width:Math.max(12, 404 * row.share * enter), height:12, borderRadius:6, backgroundColor:row.share === best && best > 0 ? '#3de0d4' : '#7f8bb3'}} />
                </div>;
              })}
        """ : """
              <div style={{position:'absolute', left:28, top:\(head), width:404, height:110, fontSize:92, lineHeight:'110px', fontWeight:800, color:'#3de0d4'}}>{\(field?.kind == .rating ? "(field.average || 0).toFixed(1) + ' / 5'" : "String(field.total || 0)")}</div>
        """
        return file(width: BroadcastFrame.width, height: BroadcastFrame.height, frames: BroadcastFrame.fps * 2, props: live, """
          const field = (live.fields || []).find((item: any) => item.id === \(id)) || { total: live.table?.total || 0, average: 0, options: [] };
          const rows = field.options || [];
          const best = Math.max(0, ...rows.map((row: any) => row.share));
          const open = interpolate(frame, [0, 12], [0, 1], clamp);
          const x = 772 + interpolate(frame, [0, 14], [60, 0], clamp);
          return <AbsoluteFill>
            <div style={{position:'absolute', left:x, top:40, width:460, height:\(height), borderRadius:26, opacity:open,
                         backgroundColor:'rgba(9,15,33,0.92)', fontFamily:'Helvetica Neue'}}>
              <div style={{position:'absolute', left:28, top:26, width:8, height:40, borderRadius:4, backgroundColor:'#3de0d4'}} />
              <div style={{position:'absolute', left:50, top:24, width:382, fontSize:27, lineHeight:'34px', fontWeight:700, color:'white'}}>{\(try literal(label))}</div>
        \(content)
              <div style={{position:'absolute', left:28, bottom:18, width:404, fontSize:17, lineHeight:'24px', color:'rgba(255,255,255,0.66)'}}>{String(field.total || 0) + \(votes)}</div>
            </div>
          </AbsoluteFill>;
        """)
    }

    /// The code is drawn from the link, so it can never point somewhere else.
    static func code(_ app: LiveApp) throws -> String {
        guard let modules = LiveAppCode.modules(app.url) else { throw CocoaError(.fileWriteUnknown) }
        let address = app.url.replacingOccurrences(of: #"^https?://"#, with: "", options: .regularExpression)
        return file(width: BroadcastFrame.width, height: BroadcastFrame.height, frames: BroadcastFrame.fps, """
          const open = interpolate(frame, [0, 10], [0, 1], clamp);
          const y = 292 + interpolate(frame, [0, 14], [50, 0], clamp);
          return <AbsoluteFill>
            <div style={{position:'absolute', left:48, top:y, width:300, height:388, borderRadius:26, opacity:open,
                         backgroundColor:'white', fontFamily:'Helvetica Neue'}}>
              <svg width={244} height={244} viewBox="0 0 \(modules.count) \(modules.count)" style={{position:'absolute', left:28, top:28}}>
                <path d="\(LiveAppCode.path(modules))" fill="#090f21" />
              </svg>
              <div style={{position:'absolute', left:14, top:290, width:272, textAlign:'center', fontSize:30, lineHeight:'38px', fontWeight:800, color:'#090f21'}}>{\(try literal(String(localized: "Scan to join")))}</div>
              <div style={{position:'absolute', left:14, top:334, width:272, textAlign:'center', fontSize:\(min(17, 480 / max(1, address.count))), lineHeight:'24px', color:'#4b5470'}}>{\(try literal(address))}</div>
            </div>
          </AbsoluteFill>;
        """)
    }
}
