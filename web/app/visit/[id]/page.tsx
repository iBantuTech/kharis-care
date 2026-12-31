import { VisitDetails } from "@/components/visit-details";

// One visit (Task 19b). No data on the server: only the id from the address.
export default async function Visit({ params }: { params: Promise<{ id: string }> }) {
  return <VisitDetails id={(await params).id} />;
}
