// booklist.cpp
// Reads an XML book catalog named on the command line and prints every
// book title to the console. Uses the Apache Xerces-C++ XML library.
//
// Build:  make
// Run:    ./booklist catalog.xml

#include <iostream>
#include <string>

#include <xercesc/dom/DOM.hpp>
#include <xercesc/parsers/XercesDOMParser.hpp>
#include <xercesc/sax/HandlerBase.hpp>
#include <xercesc/util/PlatformUtils.hpp>
#include <xercesc/util/XMLString.hpp>

using namespace xercesc;

// Converts a Xerces (UTF-16) string into a normal C++ string.
static std::string toNative(const XMLCh* text)
{
    char* raw = XMLString::transcode(text);
    std::string result(raw);
    XMLString::release(&raw);
    return result;
}

int main(int argc, char* argv[])
{
    if (argc != 2) {
        std::cerr << "Usage: " << argv[0] << " <xml-file>" << std::endl;
        return 1;
    }
    const char* xmlFile = argv[1];

    // Xerces must be initialized before any other Xerces call.
    try {
        XMLPlatformUtils::Initialize();
    } catch (const XMLException& e) {
        std::cerr << "Xerces initialization failed: "
                  << toNative(e.getMessage()) << std::endl;
        return 1;
    }

    int exitCode = 0;
    {
        // The parser lives in its own scope so it is destroyed
        // before Xerces is shut down below.
        XercesDOMParser parser;
        parser.setValidationScheme(XercesDOMParser::Val_Never);
        parser.setDoNamespaces(false);

        HandlerBase errorHandler;          // turns parse errors into exceptions
        parser.setErrorHandler(&errorHandler);

        try {
            parser.parse(xmlFile);

            DOMDocument* doc = parser.getDocument();
            if (doc == nullptr || doc->getDocumentElement() == nullptr) {
                std::cerr << "Error: could not read " << xmlFile << std::endl;
                exitCode = 1;
            } else {
                XMLCh* titleTag = XMLString::transcode("title");
                DOMNodeList* titles = doc->getElementsByTagName(titleTag);
                XMLString::release(&titleTag);

                std::cout << "Book titles in " << xmlFile << ":" << std::endl;
                for (XMLSize_t i = 0; i < titles->getLength(); ++i) {
                    DOMNode* node = titles->item(i);
                    std::cout << "  " << (i + 1) << ". "
                              << toNative(node->getTextContent()) << std::endl;
                }
                std::cout << "Total: " << titles->getLength()
                          << " book(s)" << std::endl;
            }
        } catch (const XMLException& e) {
            std::cerr << "XML error: " << toNative(e.getMessage()) << std::endl;
            exitCode = 1;
        } catch (const DOMException& e) {
            std::cerr << "DOM error: " << toNative(e.getMessage()) << std::endl;
            exitCode = 1;
        } catch (const SAXParseException& e) {
            std::cerr << "Parse error in " << xmlFile << " at line "
                      << e.getLineNumber() << ": "
                      << toNative(e.getMessage()) << std::endl;
            exitCode = 1;
        } catch (...) {
            std::cerr << "Unexpected error while reading " << xmlFile << std::endl;
            exitCode = 1;
        }
    }

    XMLPlatformUtils::Terminate();
    return exitCode;
}
