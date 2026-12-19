Scrolling up through a long task no longer jumps far past the intended position in Firefox

Message rows that had not been shown yet were laid out at a fixed 100 px height, so Firefox's scroll anchoring corrected the position by up to several thousand pixels when they rendered. Each row now starts at a height estimated from its content and the pane width, and rows already seen in the current page reuse their measured height.

Rows within about one and a half screen heights are laid out before they scroll into view, so Firefox no longer corrects the position mid-scroll.
