// SPDX-License-Identifier: 0BSD

#if os(iOS)
import SwiftUI
import UIKit

/// The portrait dashboard's hub pager: a native paging `UIScrollView` with one hosted hub per page, in a fixed
/// line that stops at both ends. UIKit supplies the finger tracking, flick momentum, edge rubber-banding,
/// catching a page mid-flight, and telling a sideways swipe from a vertical scroll inside a hub.
///
/// Every scroll frame writes the live position to `scroll`; the page it settles on goes to `onPageChanged`.
/// A new `index` from outside (a title tap, LB/RB) slides the pager there, animated when the change was.
struct AeroHorizontalPager: UIViewControllerRepresentable {
    let index: Int
    let pages: [AnyView]
    let scroll: HubScroll
    let onPageChanged: (Int) -> Void

    func makeUIViewController(context: Context) -> AeroPagerController {
        let controller = AeroPagerController(index: index, scroll: scroll)
        controller.onPageChanged = onPageChanged
        controller.setPages(pages)
        return controller
    }

    func updateUIViewController(_ controller: AeroPagerController, context: Context) {
        controller.onPageChanged = onPageChanged
        controller.setPages(pages)
        controller.show(index, animated: context.transaction.animation != nil)
    }
}

final class AeroPagerController: UIViewController, UIScrollViewDelegate {
    private let scrollView = UIScrollView()
    private var hosts: [UIHostingController<AnyView>] = []
    private let scroll: HubScroll
    /// The page the pager rests on or is heading to.
    private var index: Int
    /// Page width at the last layout; 0 until the first one.
    private var pageWidth: CGFloat = 0
    var onPageChanged: (Int) -> Void = { _ in }

    init(index: Int, scroll: HubScroll) {
        self.index = index
        self.scroll = scroll
        super.init(nibName: nil, bundle: nil)
        if scroll.progress != CGFloat(index) { scroll.progress = CGFloat(index) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        scrollView.backgroundColor = .clear
        scrollView.delegate = self
        scrollView.isPagingEnabled = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.bounces = true
        scrollView.alwaysBounceHorizontal = true
        scrollView.alwaysBounceVertical = false
        scrollView.isDirectionalLockEnabled = true
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.scrollsToTop = false
        view.addSubview(scrollView)
    }

    func setPages(_ pages: [AnyView]) {
        guard hosts.isEmpty else {
            for (host, page) in zip(hosts, pages) { host.rootView = page }
            return
        }
        loadViewIfNeeded()
        hosts = pages.map { page in
            let host = UIHostingController(rootView: page)
            host.view.backgroundColor = .clear
            // The SwiftUI parent already keeps the pager inside the safe area; pages sliding sideways must not re-inset.
            host.safeAreaRegions = []
            addChild(host)
            scrollView.addSubview(host.view)
            host.didMove(toParent: self)
            return host
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size
        scrollView.frame = view.bounds
        for (i, host) in hosts.enumerated() {
            host.view.frame = CGRect(x: CGFloat(i) * size.width, y: 0, width: size.width, height: size.height)
        }
        scrollView.contentSize = CGSize(width: size.width * CGFloat(hosts.count), height: size.height)
        // A new width (rotation, split screen) re-centres the current page; no page change is reported.
        if size.width != pageWidth {
            pageWidth = size.width
            scrollView.contentOffset = CGPoint(x: CGFloat(index) * size.width, y: 0)
        }
    }

    /// Slides to `target` unless the pager is already there or a finger holds it (its release then settles the page).
    func show(_ target: Int, animated: Bool) {
        guard target != index else { return }
        index = target
        guard pageWidth > 0, !scrollView.isTracking else { return }
        scrollView.setContentOffset(CGPoint(x: CGFloat(target) * pageWidth, y: 0), animated: animated)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView.bounds.width > 0 else { return }
        scroll.progress = scrollView.contentOffset.x / scrollView.bounds.width
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { settle() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settle() }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { settle() }

    private func settle() {
        guard pageWidth > 0, !hosts.isEmpty else { return }
        let page = min(max(Int((scrollView.contentOffset.x / pageWidth).rounded()), 0), hosts.count - 1)
        guard page != index else { return }
        index = page
        onPageChanged(page)
    }
}
#endif
