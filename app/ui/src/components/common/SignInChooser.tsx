import { LogIn, Mail, Wallet } from "lucide-react";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { redirectToLogin } from "@/lib/auth";

interface SignInChooserProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onConnectWallet: () => void;
}

const SignInChooser = ({ open, onOpenChange, onConnectWallet }: SignInChooserProps) => {
  const options = [
    {
      icon: Mail,
      title: "Create account with email",
      description: "New to STRATO? Sign up with your email address.",
      onClick: () => redirectToLogin(undefined, true),
    },
    {
      icon: LogIn,
      title: "Sign in with email",
      description: "You already have a STRATO account.",
      onClick: () => redirectToLogin(),
    },
    {
      icon: Wallet,
      title: "Connect a wallet",
      description: "MetaMask, Coinbase Wallet or WalletConnect. A wallet is its own account, separate from an email account.",
      onClick: onConnectWallet,
    },
  ];

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>Sign in to STRATO</DialogTitle>
          <DialogDescription>Choose how you want to use STRATO.</DialogDescription>
        </DialogHeader>
        <div className="space-y-2 pt-1">
          {options.map(({ icon: Icon, title, description, onClick }) => (
            <button
              key={title}
              type="button"
              onClick={onClick}
              className="w-full flex items-start gap-3 rounded-lg border border-border p-3 text-left hover:bg-muted/50 transition-colors"
            >
              <Icon className="w-5 h-5 mt-0.5 shrink-0 text-blue-500" />
              <span>
                <span className="block text-sm font-semibold text-foreground">{title}</span>
                <span className="block text-xs text-muted-foreground">{description}</span>
              </span>
            </button>
          ))}
        </div>
      </DialogContent>
    </Dialog>
  );
};

export default SignInChooser;
