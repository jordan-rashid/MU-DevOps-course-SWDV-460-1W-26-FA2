// xmlbooks - SWDV 460 (Jordan Rashid)
//
// Reads the XML file named on the command line, parses it with libxml2,
// and prints every <book><title> to the console.
//
// Usage: xmlbooks <file.xml>
//
// Build: make            (see Makefile; needs libxml2-devel / libxml2-dev)

#include <libxml/parser.h>
#include <libxml/tree.h>
#include <libxml/xpath.h>

#include <iostream>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

namespace {

// Small RAII wrappers so every libxml2 object is freed on every exit path.
struct DocDeleter     { void operator()(xmlDoc* p)            const { xmlFreeDoc(p); } };
struct CtxDeleter     { void operator()(xmlXPathContext* p)   const { xmlXPathFreeContext(p); } };
struct ObjDeleter     { void operator()(xmlXPathObject* p)    const { xmlXPathFreeObject(p); } };
struct XmlCharDeleter { void operator()(xmlChar* p)           const { xmlFree(p); } };

using DocPtr  = std::unique_ptr<xmlDoc, DocDeleter>;
using CtxPtr  = std::unique_ptr<xmlXPathContext, CtxDeleter>;
using ObjPtr  = std::unique_ptr<xmlXPathObject, ObjDeleter>;
using TextPtr = std::unique_ptr<xmlChar, XmlCharDeleter>;

// Returns all book titles in document order. Throws std::runtime_error on failure.
std::vector<std::string> readTitles(const std::string& path) {
    // XML_PARSE_NONET: never fetch external entities from the network.
    DocPtr doc(xmlReadFile(path.c_str(), nullptr, XML_PARSE_NONET | XML_PARSE_NOBLANKS));
    if (!doc) {
        throw std::runtime_error("could not read or parse XML file: " + path);
    }

    CtxPtr ctx(xmlXPathNewContext(doc.get()));
    if (!ctx) {
        throw std::runtime_error("could not create XPath context");
    }

    ObjPtr result(xmlXPathEvalExpression(BAD_CAST "//book/title", ctx.get()));
    if (!result) {
        throw std::runtime_error("XPath evaluation failed");
    }

    std::vector<std::string> titles;
    xmlNodeSet* nodes = result->nodesetval;
    const int count = nodes ? nodes->nodeNr : 0;
    for (int i = 0; i < count; ++i) {
        TextPtr text(xmlNodeGetContent(nodes->nodeTab[i]));
        titles.emplace_back(text ? reinterpret_cast<const char*>(text.get()) : "");
    }
    return titles;
}

}  // namespace

int main(int argc, char* argv[]) {
    if (argc != 2) {
        std::cerr << "Usage: " << argv[0] << " <file.xml>\n";
        return 2;
    }

    LIBXML_TEST_VERSION  // aborts if the headers and the runtime library disagree

    int status = 0;
    try {
        const std::vector<std::string> titles = readTitles(argv[1]);
        std::cout << "Book titles in " << argv[1] << " (" << titles.size() << "):\n";
        for (std::size_t i = 0; i < titles.size(); ++i) {
            std::cout << "  " << (i + 1) << ". " << titles[i] << '\n';
        }
        if (titles.empty()) {
            std::cerr << "warning: no <book><title> elements found\n";
            status = 1;
        }
    } catch (const std::exception& e) {
        std::cerr << "error: " << e.what() << '\n';
        status = 1;
    }

    xmlCleanupParser();
    return status;
}
