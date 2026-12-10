import Contacts
import Foundation

// `contacts_search` through the Contacts framework: name, organisation, emails and phone
// numbers only, the keys fetched being exactly those (plus what the name formatter needs),
// so nothing else of a contact is ever read. Reads the authorization status first and
// never calls `requestAccess`, so a tool call can't show a prompt (plan D5).
public actor ContactsFrameworkAccess: MacContactsAccess {
    private let contactStore = CNContactStore()

    public init() {}

    public func contacts(matchingName name: String, maximumContactCount: Int) async throws(MacDataAccessError) -> [MacContact] {
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else {
            throw .accessNotGranted(.contacts)
        }
        let keysToFetch: [CNKeyDescriptor] = [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
        ]
        let matchingContacts: [CNContact]
        do {
            matchingContacts = try contactStore.unifiedContacts(matching: CNContact.predicateForContacts(matchingName: name), keysToFetch: keysToFetch)
        } catch {
            throw .failed(detail: error.localizedDescription)
        }
        return matchingContacts.prefix(maximumContactCount).map { contact in
            let organizationName = contact.organizationName
            return MacContact(
                name: CNContactFormatter.string(from: contact, style: .fullName) ?? organizationName,
                organization: organizationName.isEmpty ? nil : organizationName,
                emailAddresses: contact.emailAddresses.map { $0.value as String },
                phoneNumbers: contact.phoneNumbers.map { $0.value.stringValue })
        }
    }
}
