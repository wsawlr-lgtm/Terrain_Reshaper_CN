# encoding: UTF-8
# Terrain Reshaper CN v1.2 - SketchUp 2026+
# Pure Ruby / SketchUp API. No external dependencies.
#
# v1.2 changes:
#   1. Robust point de-duplication before add_face (fixes "Duplicate points in array").
#   2. Multi-height terrain sampling with near-vertical face rejection and
#      continuity-preferred layer selection (no cliff projection artefacts).
#   3. Boundary auto-clipping with welded vertices + small-hole filling.
#   4. Flat regions are emitted as single uniform quad faces.
#   5. Adaptive quadtree refinement (2:1 balanced) on steep / ridge / gully areas.
#   6. Built-in topology quality check command and post-run report.
require 'sketchup.rb'

module TerrainReshaperCN
  extend self

  VERSION  = '1.2.0'
  MENU_NAME = '地形拓扑优化'

  def tr(msg)
    msg
  end

  # ------------------------------------------------------------------
  # Low-level geometry helpers. Points are plain [x, y, z] arrays.
  # ------------------------------------------------------------------

  def xy_area2(a, b, c)
    (b[0] - a[0]) * (c[1] - a[1]) - (c[0] - a[0]) * (b[1] - a[1])
  end

  def normal3(a, b, c)
    ux = b[0] - a[0]; uy = b[1] - a[1]; uz = b[2] - a[2]
    vx = c[0] - a[0]; vy = c[1] - a[1]; vz = c[2] - a[2]
    nx = uy * vz - uz * vy
    ny = uz * vx - ux * vz
    nz = ux * vy - uy * vx
    len = Math.sqrt(nx * nx + ny * ny + nz * nz)
    return nil if len < 1.0e-12
    [nx / len, ny / len, nz / len]
  end

  def dist3(a, b)
    dx = a[0] - b[0]; dy = a[1] - b[1]; dz = a[2] - b[2]
    Math.sqrt(dx * dx + dy * dy + dz * dz)
  end

  # Goal 1: remove every duplicate / near-duplicate point before add_face.
  def dedup_points(points, tol)
    out = []
    tol2 = tol * tol
    points.each do |p|
      next if p.nil?
      dup = false
      out.each do |q|
        dx = p[0] - q[0]; dy = p[1] - q[1]; dz = p[2] - q[2]
        if dx * dx + dy * dy + dz * dz <= tol2
          dup = true
          break
        end
      end
      out << p unless dup
    end
    if out.length > 1
      f = out.first; l = out.last
      dx = f[0] - l[0]; dy = f[1] - l[1]; dz = f[2] - l[2]
      out.pop if dx * dx + dy * dy + dz * dz <= tol2
    end
    out
  end

  def polygon_xy_area(points)
    return 0.0 if points.length < 3
    s = 0.0
    points.each_index do |i|
      a = points[i]
      b = points[(i + 1) % points.length]
      s += a[0] * b[1] - b[0] * a[1]
    end
    (s * 0.5).abs
  end

  def barycentric_height(x, y, tri, slack = 1.0e-7)
    a, b, c = tri
    den = xy_area2(a, b, c)
    return nil if den.abs < 1.0e-12
    u = xy_area2([x, y, 0.0], b, c) / den
    v = xy_area2(a, [x, y, 0.0], c) / den
    w = 1.0 - u - v
    return nil if u < -slack || v < -slack || w < -slack
    u * a[2] + v * b[2] + w * c[2]
  end

  # --- Sutherland-Hodgman clipping (2D), used for boundary cells ---
  def clip_poly_edge(poly, a, b, orientation, tol)
    out = []
    return out if poly.empty?
    inside = lambda do |p|
      cross = (b[0] - a[0]) * (p[1] - a[1]) - (b[1] - a[1]) * (p[0] - a[0])
      orientation * cross >= -tol
    end
    intersect = lambda do |p1, p2|
      x1 = p1[0]; y1 = p1[1]; x2 = p2[0]; y2 = p2[1]
      dx1 = b[0] - a[0]; dy1 = b[1] - a[1]
      dx2 = x2 - x1; dy2 = y2 - y1
      den = dx1 * dy2 - dy1 * dx2
      return [x2, y2] if den.abs < 1.0e-12
      t = -(dx1 * (y1 - a[1]) - dy1 * (x1 - a[0])) / den
      [x1 + t * dx2, y1 + t * dy2]
    end
    prev = poly[-1]
    poly.each do |cur|
      pin = inside.call(prev)
      cin = inside.call(cur)
      if cin
        out << intersect.call(prev, cur) unless pin
        out << cur
      elsif pin
        out << intersect.call(prev, cur)
      end
      prev = cur
    end
    out
  end

  def clip_cell_to_triangle(x0, y0, x1, y1, tri, tol)
    poly = [[x0, y0], [x1, y0], [x1, y1], [x0, y1]]
    a, b, c = tri
    area = xy_area2(a, b, c)
    return [] if area.abs < 1.0e-12
    orient = area >= 0 ? 1.0 : -1.0
    [[a, b], [b, c], [c, a]].each do |edge|
      poly = clip_poly_edge(poly, edge[0], edge[1], orient, tol)
      return [] if poly.length < 3
    end
    tol2 = tol * tol
    cleaned = []
    poly.each do |p|
      dup = cleaned.any? { |q| (p[0] - q[0])**2 + (p[1] - q[1])**2 <= tol2 }
      cleaned << p unless dup
    end
    if cleaned.length > 1
      f = cleaned.first; l = cleaned.last
      cleaned.pop if (f[0] - l[0])**2 + (f[1] - l[1])**2 <= tol2
    end
    cleaned
  end

  # ------------------------------------------------------------------
  # Face collection / triangulation
  # ------------------------------------------------------------------

  def collect_faces(entities, transform, faces, sources)
    entities.each do |ent|
      if ent.is_a?(Sketchup::Face)
        faces << [ent, transform]
      elsif ent.is_a?(Sketchup::Group)
        sources << ent
        collect_faces(ent.entities, transform * ent.transformation, faces, sources)
      elsif ent.is_a?(Sketchup::ComponentInstance)
        sources << ent
        collect_faces(ent.definition.entities, transform * ent.transformation, faces, sources)
      end
    end
  end

  def face_triangles(face, tr)
    verts = face.outer_loop.vertices.map { |v| v.position.transform(tr) }
    pts = verts.map { |p| [p.x.to_f, p.y.to_f, p.z.to_f] }
    return [] if pts.length < 3
    tris = []
    (1...(pts.length - 1)).each { |i| tris << [pts[0], pts[i], pts[i + 1]] }
    tris
  rescue
    []
  end

  # ------------------------------------------------------------------
  # Spatial index for candidate triangle lookup
  # ------------------------------------------------------------------

  def build_index(tris, minx, miny, maxx, maxy, div = 64)
    cells = Hash.new { |h, k| h[k] = [] }
    dx = (maxx - minx) / div; dy = (maxy - miny) / div
    dx = 1.0 if dx < 1.0e-6
    dy = 1.0 if dy < 1.0e-6
    tris.each_with_index do |t, idx|
      xs = t.map { |p| p[0] }; ys = t.map { |p| p[1] }
      ix0 = [((xs.min - minx) / dx).floor - 1, 0].max
      ix1 = [((xs.max - minx) / dx).floor + 1, div - 1].min
      iy0 = [((ys.min - miny) / dy).floor - 1, 0].max
      iy1 = [((ys.max - miny) / dy).floor + 1, div - 1].min
      (ix0..ix1).each do |ix|
        (iy0..iy1).each { |iy| cells[[ix, iy]] << idx }
      end
    end
    { cells: cells, dx: dx, dy: dy, div: div, minx: minx, miny: miny }
  end

  def candidates_at(index, x, y)
    ix = ((x - index[:minx]) / index[:dx]).floor
    iy = ((y - index[:miny]) / index[:dy]).floor
    return [] if ix < 0 || iy < 0 || ix >= index[:div] || iy >= index[:div]
    index[:cells][[ix, iy]] || []
  end

  # Goal 2: choose a height among overlapping surfaces.
  def choose_height(vals, reference, strategy, continuity_tol)
    return nil if vals.empty?
    case strategy
    when 'top'
      return vals.max_by { |v| v[0] }[0]
    when 'bottom'
      return vals.min_by { |v| v[0] }[0]
    end
    if reference
      best = vals.min_by { |v| (v[0] - reference).abs }
      return best[0] if (best[0] - reference).abs <= continuity_tol
    end
    # Fallback: prefer flatter (more horizontal) surfaces, then top.
    # vals entries are [z, |normal.z|].
    vals.sort_by { |v| [-v[1], -v[0]] }.first[0]
  end

  def height_at(x, y)
    key = [(x / @qstep).round, (y / @qstep).round]
    return @zcache[key] if @zcache.key?(key)
    vals = []
    candidates_at(@index, x, y).each do |idx|
      z = barycentric_height(x, y, @tris[idx])
      next if z.nil?
      n = @normals[idx]
      vals << [z, n[2].abs]
    end
    z = choose_height(vals, @last_z, @opts[:surface], @opts[:continuity_tol])
    @last_z = z unless z.nil?
    @zcache[key] = z
  end

  # ------------------------------------------------------------------
  # Adaptive quadtree (Goals 4 & 5)
  # ------------------------------------------------------------------

  def cell_bounds(level, ix, iy)
    s = @step / (2**level)
    x0 = @minx + ix * s
    y0 = @miny + iy * s
    [x0, y0, x0 + s, y0 + s]
  end

  def cell_roughness(x0, y0, x1, y1)
    zs = []
    [[x0, y0], [x1, y0], [x1, y1], [x0, y1], [(x0 + x1) / 2.0, (y0 + y1) / 2.0]].each do |x, y|
      z = height_at(x, y)
      return nil if z.nil?
      zs << z
    end
    size = [x1 - x0, y1 - y0].max
    span = zs[0..3].max - zs[0..3].min
    curvature = (zs[4] - (zs[0] + zs[1] + zs[2] + zs[3]) / 4.0).abs
    [span / size, curvature / size]
  end

  # Each base cell (ix, iy) carries one uniform refinement level L. Its
  # subcells are indexed globally at level L as ix*2^L + si. This keeps the
  # neighbour lookup O(1) and guarantees 2:1 balance with a simple pass.
  def build_quadtree
    @levels = Array.new(@nx) { Array.new(@ny, 0) }
    @cells = {}
    return if @max_level < 1

    @max_level.times do |pass|
      target = pass + 1
      (0...@nx).each do |ix|
        (0...@ny).each do |iy|
          next unless @levels[ix][iy] == pass
          n = 1 << pass
          s = @step / n.to_f
          rough = false
          (0...n).each do |si|
            (0...n).each do |sj|
              x0 = @minx + (ix * n + si) * s
              y0 = @miny + (iy * n + sj) * s
              r = cell_roughness(x0, y0, x0 + s, y0 + s)
              next if r.nil?
              if r[0] > @rough_threshold || r[1] > @curv_threshold
                rough = true
                break
              end
            end
            break if rough
          end
          @levels[ix][iy] = target if rough
        end
      end
    end

    # 2:1 balance - neighbouring base cells differ by at most one level.
    32.times do
      changed = false
      (0...@nx).each do |ix|
        (0...@ny).each do |iy|
          [[-1, 0], [1, 0], [0, -1], [0, 1]].each do |dx, dy|
            nx = ix + dx; ny = iy + dy
            next if nx < 0 || ny < 0 || nx >= @nx || ny >= @ny
            if @levels[nx][ny] > @levels[ix][iy] + 1
              @levels[ix][iy] = @levels[nx][ny] - 1
              changed = true
            end
          end
        end
      end
      break unless changed
    end

    (0...@nx).each do |ix|
      (0...@ny).each do |iy|
        level = @levels[ix][iy]
        n = 1 << level
        (0...n).each do |si|
          (0...n).each do |sj|
            @cells[[level, ix * n + si, iy * n + sj]] = true
          end
        end
      end
    end
  end

  def edge_needs_mid(level, gx, gy, side)
    nx, ny = case side
             when 0 then [gx, gy - 1]
             when 1 then [gx + 1, gy]
             when 2 then [gx, gy + 1]
             else [gx - 1, gy]
             end
    shift = level
    bx = nx >> shift; by = ny >> shift
    return false if bx < 0 || by < 0 || bx >= @nx || by >= @ny
    @levels[bx][by] > level
  end

  def cell_outline(level, ix, iy)
    x0, y0, x1, y1 = cell_bounds(level, ix, iy)
    corners = [[x0, y0], [x1, y0], [x1, y1], [x0, y1]]
    pts = []
    4.times do |i|
      a = corners[i]
      b = corners[(i + 1) % 4]
      pts << a
      pts << [(a[0] + b[0]) / 2.0, (a[1] + b[1]) / 2.0] if edge_needs_mid(level, ix, iy, i)
    end
    pts
  end

  # ------------------------------------------------------------------
  # Face creation
  # ------------------------------------------------------------------

  def add_face_points(ents, pts3)
    pts = dedup_points(pts3, @tol)
    return nil if pts.length < 3
    return nil if polygon_xy_area(pts) < @min_area
    face = ents.add_face(pts.map { |p| Geom::Point3d.new(p[0], p[1], p[2]) })
    return nil unless face && face.valid?
    return nil if face.area < @min_area
    face
  rescue
    nil
  end

  def cell_candidate_tris(x0, y0, x1, y1)
    ids = []
    [[x0, y0], [x1, y0], [x1, y1], [x0, y1], [(x0 + x1) / 2.0, (y0 + y1) / 2.0]].each do |x, y|
      ids.concat(candidates_at(@index, x, y))
    end
    ids.uniq
  end

  # Goal 3: boundary cells are clipped against source triangles; all points
  # are de-duplicated and welded through the shared quantised cache.
  def add_boundary_faces(ents, x0, y0, x1, y1)
    made = 0
    cell_candidate_tris(x0, y0, x1, y1).each do |ti|
      tri = @tris[ti]
      poly = clip_cell_to_triangle(x0, y0, x1, y1, tri, @clip_tol)
      next if poly.length < 3
      pts3 = []
      poly.each do |xy|
        z = barycentric_height(xy[0], xy[1], tri)
        break if z.nil?
        pts3 << [xy[0], xy[1], z]
      end
      next if pts3.length < 3
      face = add_face_points(ents, pts3)
      made += 1 if face
    end
    made
  end

  # Goal 3: fill small boundary loops (thin gaps between clipped fragments).
  def fill_small_holes(ents, generated, max_area)
    edge_faces = Hash.new { |h, k| h[k] = [] }
    generated.each do |f|
      next unless f.valid?
      f.edges.each { |e| edge_faces[e] << f }
    end
    boundary = edge_faces.select { |_e, fs| fs.length == 1 }.keys
    return 0 if boundary.empty?

    node_pts = {}
    adj = Hash.new { |h, k| h[k] = [] }
    boundary.each do |e|
      a = e.start.position; b = e.end.position
      ka = [(a.x / @qstep).round, (a.y / @qstep).round, (a.z / @qstep).round]
      kb = [(b.x / @qstep).round, (b.y / @qstep).round, (b.z / @qstep).round]
      node_pts[ka] ||= [a.x.to_f, a.y.to_f, a.z.to_f]
      node_pts[kb] ||= [b.x.to_f, b.y.to_f, b.z.to_f]
      adj[ka] << kb
      adj[kb] << ka
    end

    visited = {}
    filled = 0
    node_pts.keys.each do |start|
      next if visited[start]
      next unless adj[start].length == 2
      loop = [start]
      visited[start] = true
      prev = nil
      cur = start
      closed = false
      256.times do
        nxts = adj[cur].reject { |n| n == prev }
        break if nxts.empty?
        nxt = nxts.first
        if nxt == start
          closed = true
          break
        end
        break if visited[nxt]
        visited[nxt] = true
        loop << nxt
        prev = cur
        cur = nxt
      end
      next unless closed && loop.length >= 3
      pts = loop.map { |k| node_pts[k] }
      area = polygon_xy_area(pts)
      next if area > max_area || area < @min_area
      face = add_face_points(ents, pts)
      generated << face if face
      filled += 1 if face
    end
    filled
  end

  def hide_coplanar_edges(generated)
    edges = {}
    generated.each do |f|
      next unless f.valid?
      f.edges.each { |e| edges[e.object_id] = e }
    end
    edges.each_value do |e|
      next unless e.valid? && e.faces.length == 2
      n1 = e.faces[0].normal
      n2 = e.faces[1].normal
      e.hidden = true if n1.dot(n2) > 0.999999
    end
  end

  # ------------------------------------------------------------------
  # Goal 6: topology quality check
  # ------------------------------------------------------------------

  def quality_stats(entities, qstep)
    faces = entities.grep(Sketchup::Face)
    edges = entities.grep(Sketchup::Edge)
    verts = entities.grep(Sketchup::Vertex)
    boundary_edges = edges.count { |e| e.faces.length == 1 }
    nonmanifold = edges.count { |e| e.faces.length > 2 }
    degenerate = faces.count { |f| f.area < 1.0e-8 }
    seen = {}
    duplicates = 0
    verts.each do |v|
      k = [(v.position.x / qstep).round, (v.position.y / qstep).round, (v.position.z / qstep).round]
      duplicates += 1 if seen.key?(k)
      seen[k] = true
    end
    flipped = 0
    edges.each do |e|
      next unless e.faces.length == 2
      # On a consistent terrain mesh, adjacent faces share the same winding,
      # so their normals point the same way. Opposing normals => flipped face.
      flipped += 1 if e.faces[0].normal.dot(e.faces[1].normal) < -0.5
    end
    {
      faces: faces.length, edges: edges.length, vertices: verts.length,
      boundary_edges: boundary_edges, nonmanifold: nonmanifold,
      degenerate: degenerate, duplicates: duplicates, flipped: flipped
    }
  end

  def quality_report(stats)
    "面: #{stats[:faces]}  边: #{stats[:edges]}  顶点: #{stats[:vertices]}\n" \
    "边界边(含外轮廓): #{stats[:boundary_edges]}\n" \
    "非流形边: #{stats[:nonmanifold]}   退化面: #{stats[:degenerate]}\n" \
    "重合顶点: #{stats[:duplicates]}   法向不一致边: #{stats[:flipped]}"
  end

  def check_topology_command
    model = Sketchup.active_model
    sel = model.selection
    entities = if sel.empty?
                 model.active_entities
               else
                 e = sel.first
                 if e.is_a?(Sketchup::Group)
                   e.entities
                 elsif e.is_a?(Sketchup::ComponentInstance)
                   e.definition.entities
                 else
                   model.active_entities
                 end
               end
    faces = entities.grep(Sketchup::Face)
    if faces.empty?
      UI.messagebox('当前范围没有可检查的面。请选择地形群组/组件，或在空白模型状态下检查活动图层。')
      return
    end
    xs = []; ys = []; zs = []
    faces.each do |f|
      f.vertices.each do |v|
        xs << v.position.x; ys << v.position.y; zs << v.position.z
      end
    end
    span = [xs.max - xs.min, ys.max - ys.min, zs.max - zs.min].max
    qstep = [span * 1.0e-6, 1.0e-6].max
    stats = quality_stats(entities, qstep)
    UI.messagebox("拓扑质量检查结果\n\n#{quality_report(stats)}")
    puts "[TerrainReshaperCN] #{quality_report(stats)}"
  end

  # ------------------------------------------------------------------
  # Main entry
  # ------------------------------------------------------------------

  def run
    model = Sketchup.active_model
    selection = model.selection
    if selection.empty?
      UI.messagebox('请先选择需要优化的地形网格（群组、组件或面）。')
      return
    end

    faces = []
    sources = []
    collect_faces(selection.to_a, Geom::Transformation.new, faces, sources)
    sources = selection.to_a.select { |e| e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance) }
    if faces.empty?
      UI.messagebox('没有找到可处理的地形面。请选中地形群组/组件，或直接选择地形面。')
      return
    end

    # Goal 2: reject near-vertical faces - they cannot be represented as a height field.
    tris = []
    normals = []
    faces.each do |face, tr|
      face_triangles(face, tr).each do |t|
        n = normal3(t[0], t[1], t[2])
        next if n.nil?
        next if xy_area2(t[0], t[1], t[2]).abs < 1.0e-10
        next if n[2].abs < 0.05
        tris << t
        normals << n
      end
    end
    if tris.empty?
      UI.messagebox('没有找到有效的 XY 投影三角面。请确认地形不是垂直墙面。')
      return
    end

    @tris = tris
    @normals = normals
    xs = tris.flatten(1).map { |p| p[0] }
    ys = tris.flatten(1).map { |p| p[1] }
    @minx = xs.min; @maxx = xs.max
    @miny = ys.min; @maxy = ys.max

    tags = if model.respond_to?(:tags)
             model.tags.map(&:name).sort
           else
             model.layers.map(&:name).sort
           end
    tags = ['Layer0'] if tags.empty?
    active = if model.respond_to?(:active_tag)
               model.active_tag.name
             else
               model.active_layer.name
             end
    defaults = [active, '是', '否', '是', '1000', '是', '2', '自动']
    lists = [tags.join('|'), '是|否', '是|否', '是|否', nil, '是|否', '1|2|3', '自动|最高|最低']
    prompts = ['目标图层：', '创建群组：', '删除原始地形：', '隐藏共面边：', '网格间距（mm）：',
               '自适应细分：', '最大细分级数：', '多层地形策略：']
    values = UI.inputbox(prompts, defaults, lists, '地形拓扑优化 v1.2 设置')
    return unless values

    layer_name, create_group, delete_original, hide_coplanar, spacing_mm, adaptive, level_txt, surface = values
    step_mm = spacing_mm.to_f
    if step_mm <= 0
      UI.messagebox('网格间距必须大于 0。')
      return
    end
    @step = step_mm.mm
    @nx = ((@maxx - @minx) / @step).floor
    @ny = ((@maxy - @miny) / @step).floor
    if @nx < 1 || @ny < 1
      UI.messagebox('网格间距过大，无法生成网格。请减小网格间距。')
      return
    end
    if @nx * @ny > 200_000
      UI.messagebox("预计基础网格单元约 #{@nx * @ny} 个，数量过大。请增大网格间距后重试。")
      return
    end

    @opts = {
      surface: surface,
      continuity_tol: [@step * 3.0, 1.0].max
    }
    @max_level = (adaptive == '是') ? [level_txt.to_i, 3].min : 0
    @rough_threshold = 0.35
    @curv_threshold  = 0.20
    @tol = [@step * 1.0e-5, 1.0e-6].max
    @clip_tol = @tol
    @qstep = @step * 1.0e-4
    @min_area = (@step * @step) * 1.0e-8
    @zcache = {}
    @last_z = nil
    @index = build_index(tris, @minx, @miny, @maxx, @maxy)

    # Seed the height cache in row-major order for continuity-based layer choice.
    (0..@nx).each do |ix|
      (0..@ny).each do |iy|
        height_at(@minx + ix * @step, @miny + iy * @step)
      end
    end
    build_quadtree

    model.start_operation('地形拓扑优化 v1.2', true)
    begin
      target = model.active_entities
      group = nil
      if create_group == '是'
        group = model.active_entities.add_group
        group.name = '地形拓扑优化 v1.2'
        layer_obj = if model.respond_to?(:tags)
                      (model.tags[layer_name] || model.tags.add(layer_name))
                    else
                      (model.layers[layer_name] || model.layers.add(layer_name))
                    end
        if group.respond_to?(:tag=)
          group.tag = layer_obj
        else
          group.layer = layer_obj
        end
        target = group.entities
      end

      generated = []
      made = 0
      skipped = 0
      patches = 0
      @cells.keys.sort_by { |l, x, y| [l, x, y] }.each do |level, ix, iy|
        outline = cell_outline(level, ix, iy)
        zs = outline.map { |xy| height_at(xy[0], xy[1]) }
        if zs.any?(&:nil?)
          x0, y0, x1, y1 = cell_bounds(level, ix, iy)
          n = add_boundary_faces(target, x0, y0, x1, y1)
          if n > 0
            patches += n
          else
            skipped += 1
          end
          next
        end
        pts3 = outline.each_with_index.map { |xy, i| [xy[0], xy[1], zs[i]] }
        face = add_face_points(target, pts3)
        if face
          generated << face
          made += 1
        else
          skipped += 1
          x0, y0, x1, y1 = cell_bounds(level, ix, iy)
          patches += add_boundary_faces(target, x0, y0, x1, y1)
        end
      end

      holes = fill_small_holes(target, generated, @step * @step * 0.5)
      hide_coplanar_edges(generated) if hide_coplanar == '是'

      if made + patches == 0
        group.erase! if group
        model.abort_operation
        UI.messagebox('没有生成有效网格。请确认所选地形是连续的单层三角网格，并检查网格间距。')
        return
      end

      if delete_original == '是'
        sources.each { |s| s.erase! if s.valid? }
        if sources.empty?
          selection.to_a.each { |e| e.erase! if e.valid? && e.respond_to?(:erase!) }
        end
      end

      stats = quality_stats(target, @qstep)
      model.commit_operation
      UI.messagebox(
        "地形拓扑优化 v1.2 完成！\n\n" \
        "均匀四边形/自适应面: #{made}\n" \
        "边界裁切补片: #{patches}\n" \
        "小孔洞填补: #{holes}\n" \
        "跳过无效单元: #{skipped}\n" \
        "网格间距: #{spacing_mm} mm   细分级数上限: #{@max_level}\n\n" \
        "拓扑检查: 面 #{stats[:faces]} / 边界边 #{stats[:boundary_edges]} / " \
        "退化 #{stats[:degenerate]} / 非流形 #{stats[:nonmanifold]}\n\n" \
        "可用菜单「检查拓扑质量」获取完整报告。"
      )
    rescue => e
      model.abort_operation
      UI.messagebox("处理失败：#{e.class}\n#{e.message}\n\n请打开「窗口 → Ruby 控制台」查看详细信息。")
      puts e.backtrace
    end
  end

  unless file_loaded?(__FILE__)
    cmd = UI::Command.new(MENU_NAME) { run }
    cmd.tooltip = '地形拓扑优化 v1.2'
    cmd.status_bar_text = '自适应地形重采样为四边形网格，含边界裁切与拓扑检查'
    icon_dir = File.join(__dir__, 'terrain_reshaper_cn')
    small = File.join(icon_dir, 'icon16.png')
    large = File.join(icon_dir, 'icon24.png')
    if File.exist?(small) && File.exist?(large)
      cmd.small_icon = small
      cmd.large_icon = large
    end
    toolbar = UI::Toolbar.new(MENU_NAME)
    toolbar.add_item(cmd)
    toolbar.show
    @toolbar = toolbar
    UI.menu('Extensions').add_item('地形拓扑优化…') { run }
    UI.menu('Tools').add_item('地形拓扑优化…') { run }
    qcmd = UI::Command.new('检查拓扑质量') { check_topology_command }
    UI.menu('Extensions').add_item('检查拓扑质量…') { qcmd.run }
    file_loaded(__FILE__)
  end
end
