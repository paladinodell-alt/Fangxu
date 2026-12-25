import AppKit
import SwiftUI

/// The introduction is a synthetic showcase of the production compact renderer.
/// Switching examples only changes what is drawn; no actual provider is called.
struct GuideShowcase: View {
  let topInset: CGFloat
  let onNext: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @StateObject private var previewStore = Store()
  @State private var sampleIndex: Int
  @State private var manuallySelected = false

  private static let examples: [(SettingsCompactSample, String, String)] = {
    var samples: [(SettingsCompactSample, String, String)] = [
      (.tool, "正在执行", "正在运行的工具和状态，真实读到的 5 小时额度及速率。"),
      (.approval, "需要确认", "只提示等待；请回到原智能体软件完成审批。"),
      (.question, "需要回答", "只提示待回复；问题与回答留在原智能体软件。"),
      (.completed, "任务完成", "状态自动更新，完成后不自动展开抢占你的工作。")
    ]
    return samples
  }()
  private var examples: [(SettingsCompactSample,String,String)] { Self.examples }

  init(topInset: CGFloat = 0, initialSampleIndex:Int = 0, onNext: @escaping () -> Void) {
    self.topInset = max(0, topInset)
    self.onNext = onNext
    _sampleIndex = State(initialValue:min(Self.examples.count-1,max(0,initialSampleIndex)))
  }

  private var sample: SettingsCompactSample { examples[sampleIndex].0 }
  private var quiet: Bool { reduceMotion || flag("quiet") }

  var body: some View {
    GeometryReader { geo in
      let size = geo.size
      let width = min(650,max(300,size.width-52))
      let small = size.height < 620
      ZStack(alignment:.top) {
        background(size: size)
        SettingsCompactPreview(s:previewStore,sample:sample,detailed:false,followsScreen:false,staticFrame:true)
          .padding(.top,max(0, topInset-30))
          .allowsHitTesting(false)
        VStack(spacing:small ? 10 : 18) {
          HStack(spacing: 8) {
            FangxuBrandMark().frame(width:16,height:16)
            Text("方序 · 状态演示").font(.system(size:12,weight:.semibold)).tracking(1.3)
              .foregroundStyle(Color(red:0.4,green:0.76,blue:0.84))
          }
          Text("编码状态，一眼就懂")
            .font(.system(size:small ? 30 : 38,weight:.bold))
          Text("不用反复切换窗口，重要状态留在屏幕顶部。")
            .font(.system(size:14)).foregroundStyle(.white.opacity(0.64))
            .multilineTextAlignment(.center)
          VStack(spacing:small ? 12 : 18) {
            Text("合成预览 · 非实时数据").font(.system(size:11,weight:.medium))
              .foregroundStyle(.white.opacity(0.42))
            SettingsCompactPreview(s:previewStore,sample:sample,detailed:false,followsScreen:false,staticFrame:quiet)
              .scaleEffect(1.55)
              .frame(height:54)
            Text(examples[sampleIndex].1).font(.system(size:20,weight:.semibold))
              .foregroundStyle(.white)
            Text(examples[sampleIndex].2).font(.system(size:13))
              .foregroundStyle(.white.opacity(0.67)).multilineTextAlignment(.center)
              .frame(minHeight:38)
            HStack(spacing:8) {
              ForEach(examples.indices,id:\.self) { index in
                Button {
                  manuallySelected = true
                  select(index)
                } label: {
                  Text(examples[index].1).font(.system(size:12,weight:sampleIndex==index ? .semibold : .medium))
                    .foregroundStyle(sampleIndex==index ? Color(red:0.45,green:0.84,blue:0.90):.white.opacity(0.61))
                    .frame(maxWidth:.infinity)
                    .padding(.vertical,10)
                    .background(Color.white.opacity(sampleIndex==index ? 0.12 : 0.04),in:RoundedRectangle(cornerRadius:10))
                }.buttonStyle(.plain)
                  .accessibilityAddTraits(sampleIndex==index ? [.isSelected] : [])
              }
            }
          }
          .padding(small ? 18 : 24)
          .frame(maxWidth:.infinity)
          .background(Color.black.opacity(0.58),in:RoundedRectangle(cornerRadius:22))
          .overlay(RoundedRectangle(cornerRadius:22).strokeBorder(.white.opacity(0.09),lineWidth:0.8))
          HStack(spacing:8) {
            Image(systemName:"lock.shield").foregroundStyle(Color(red:0.46,green:0.80,blue:0.74))
            Text("方序只观察状态，不接管审批或问答。")
              .font(.system(size:13,weight:.medium)).foregroundStyle(.white.opacity(0.76))
          }
          Button(action:onNext) {
            Text("继续设置").font(.system(size:15,weight:.semibold))
              .foregroundStyle(.black).frame(width:220,height:44)
              .background(.white,in:RoundedRectangle(cornerRadius:12))
          }.buttonStyle(.plain).keyboardShortcut(.defaultAction)
          GuidePageDots(count:5,active:1)
        }
        .padding(small ? 18 : 28)
        .frame(width:width)
        .frame(maxWidth:.infinity,maxHeight:.infinity)
        .padding(.top,small ? 22 : 10)
      }
      .frame(width:size.width,height:size.height)
      .clipped()
    }
    .foregroundStyle(.white)
    .preferredColorScheme(.dark)
    .task {
      guard !quiet else { return }
      for index in 1..<examples.count {
        try? await Task.sleep(for:.seconds(2.15))
        guard !Task.isCancelled,!manuallySelected else { return }
        select(index)
      }
    }
  }

  private func select(_ index:Int) {
    if quiet { sampleIndex=index }
    else { withAnimation(.easeInOut(duration:0.24)) { sampleIndex=index } }
  }

  private func background(size:CGSize) -> some View {
    ZStack {
      Color.black
      if let url = Bundle.main.url(forResource:"onboarding-wallpaper",withExtension:"jpg"),
         let wallpaper=NSImage(contentsOf:url) {
        Image(nsImage:wallpaper).resizable().scaledToFill()
          .frame(width:size.width,height:size.height).blur(radius:28).opacity(0.27)
      }
      LinearGradient(colors:[Color.black.opacity(0.26),Color.black.opacity(0.82)],startPoint:.top,endPoint:.bottom)
      RadialGradient(colors:[Color(red:0.10,green:0.25,blue:0.33).opacity(0.35),.clear],center:.top,startRadius:10,endRadius:size.width*0.6)
    }.ignoresSafeArea()
  }
}
