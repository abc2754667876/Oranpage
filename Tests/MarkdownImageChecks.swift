import CoreData

@MainActor
func markdownImageChecks(db: Library) {
    let project = db.create(.project, "图文")
    let folder = db.create(.folder, "笔记", in: project)
    let document = db.create(.markdown, "测试", in: folder)
    let local = db.create(.image, "图 1.v2", in: folder)
    let root = db.create(.image, "图 1.v2", in: project)
    let images = db.create(.folder, "images", in: folder)
    let name = "图1_模型能力与系统拓扑"
    let path = "images/\(name).png"
    func resolve(_ path: String) -> Entry? {
        db.markdownImages(for: document).image(for: path)
    }

    precondition(resolve("图%201.v2.png") == local)
    precondition(resolve("./图 1.v2.PNG?version=1#图") == local)
    precondition(resolve("../图 1.v2.png") == root)
    precondition(resolve(path) == nil)
    let figure = db.create(.image, name, in: images)
    precondition(resolve(path) == figure)
    precondition(resolve(path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!) == figure)
    let nested = db.create(.folder, "附录", in: images)
    let photo = db.create(.image, "photo.jpg", in: nested)
    precondition(resolve("./images/附录/photo.jpg") == photo)
    db.rename(images, to: "配图")
    precondition(resolve(path) == nil && resolve("配图/\(name).png") == figure)
    db.toggleTrash(images)
    precondition(resolve("配图/附录/photo.jpg") == nil)
    db.toggleTrash(images)
    precondition(resolve("配图/附录/photo.jpg") == photo)
    db.toggleTrash(photo)
    precondition(resolve("配图/附录/photo.jpg") == nil)
    db.create(.text, "正文.png", in: folder)
    for path in ["正文.png", "图 1.v2.txt", "../../图 1.v2.png", "../%2e%2e/图 1.v2.png",
                 "/图 1.v2.png", "file:///图 1.v2.png", "//example.com/a.png", "https://example.com/a.png"] {
        precondition(resolve(path) == nil, path)
    }
    print("Markdown 同级、子目录、中文路径、重命名、回收站和项目边界通过")
}
